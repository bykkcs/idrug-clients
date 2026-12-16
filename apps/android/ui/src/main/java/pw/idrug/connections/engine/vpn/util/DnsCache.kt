package pw.idrug.connections.engine.util

import android.content.Context
import android.net.DnsResolver
import android.net.Network
import android.os.Build
import android.os.CancellationSignal
import android.os.Looper
import android.os.SystemClock
import androidx.annotation.RequiresApi
import pw.idrug.connections.vpn.logging.IDrugLogger
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.util.LinkedHashMap
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.Executor
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.Semaphore
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.ScheduledThreadPoolExecutor
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.resume

private val logger = IDrugLogger("ProxyDNSCache")

/**
 * Small synchronized access-order cache. Every insertion enforces the limit,
 * so a burst of unique DNS names cannot turn cleanup into repeated full-map
 * scans or grow the process heap beyond the configured entry count.
 */
internal class BoundedLruCache<K : Any, V : Any>(private val capacity: Int) {
    private val entries = LinkedHashMap<K, V>(capacity + 1, 0.75f, true)

    init {
        require(capacity > 0) { "Cache capacity must be positive" }
    }

    operator fun get(key: K): V? = synchronized(entries) { entries[key] }

    operator fun set(key: K, value: V) = synchronized(entries) {
        entries[key] = value
        if (entries.size > capacity) {
            val iterator = entries.entries.iterator()
            iterator.next()
            iterator.remove()
        }
    }

    fun clear() = synchronized(entries) { entries.clear() }

    internal fun sizeForTest(): Int = synchronized(entries) { entries.size }

    internal fun containsForTest(key: K): Boolean = synchronized(entries) {
        entries.containsKey(key)
    }
}

/**
 * Thread-safe DNS cache with TTL-based expiry.
 *
 * Wraps [InetAddress.getAllByName] with caching so repeated lookups for the same
 * host avoid redundant system DNS calls.
 *
 * When an underlying [Network] is set (via [setUnderlyingNetwork]), DNS resolution
 * uses that network, bypassing the VPN tunnel.
 *
 * IP addresses bypass the cache entirely. Results are stored as IP strings so they
 * can be shared by both TCP ([NioSocket]) and UDP callers.
 */
object DnsCache {

    private const val DEFAULT_TTL_MS = 120_000L
    private const val MAX_CACHE_ENTRIES = 256
    private const val MAX_CONCURRENT_RESOLUTIONS = 32
    private const val DETACHED_RESOLUTION_TIMEOUT_MS = 16_000L
    private val ipv4Regex = Regex("""^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$""")
    /** Coarse character-set guard for IPv6 literals (hex, colon, dot for IPv4-mapped, `%scope`). */
    private val ipv6LiteralForm = Regex("""^[0-9A-Fa-f:.]+(?:%[0-9A-Za-z._-]+)?$""")

    private data class CacheKey(val networkGeneration: Long, val host: String)
    private data class CacheEntry(val ips: List<String>, val expiry: Long)
    private data class ResolutionContext(val generation: Long, val network: Network?, val queries: DnsQueryGeneration)

    private val cache = BoundedLruCache<CacheKey, CacheEntry>(MAX_CACHE_ENTRIES)
    private val refreshesInFlight = ConcurrentHashMap.newKeySet<CacheKey>()
    private val coldResolutionsInFlight = ConcurrentHashMap<CacheKey, CompletableFuture<List<String>>>()
    private val asyncResolutionsInFlight = ConcurrentHashMap<CacheKey, CompletableDeferred<List<String>>>()
    // Bounds the combined number of distinct cold, async and refresh lookups.
    // Single-flight waiters do not consume permits; unique-host bursts fail
    // closed instead of growing maps, coroutine jobs or the refresh queue.
    private val resolutionPermits = Semaphore(MAX_CONCURRENT_RESOLUTIONS)
    private val legacyResolverExecutor = ThreadPoolExecutor(
        2,
        2,
        0L,
        TimeUnit.MILLISECONDS,
        ArrayBlockingQueue(32),
        { runnable -> Thread(runnable, "DnsCache-legacy").apply { isDaemon = true } },
        ThreadPoolExecutor.AbortPolicy()
    )
    private val legacyTimeoutExecutor = ScheduledThreadPoolExecutor(1) { runnable ->
        Thread(runnable, "DnsCache-timeout").apply { isDaemon = true }
    }.apply {
        removeOnCancelPolicy = true
    }
    private val directCallbackExecutor = Executor { command -> command.run() }
    @Volatile
    private var activeProxyDomain: String? = null
    @Volatile
    private var applicationContext: Context? = null

    fun initialize(context: Context) {
        applicationContext = context.applicationContext
    }

    /**
     * Underlying physical network for DNS resolution. When set, [resolveAndCache]
     * resolves through the physical interface, bypassing the VPN tunnel — this
     * prevents a circular dependency where proxy DNS resolution would route
     * through the (possibly broken) proxy tunnel.
     */
    @Volatile
    private var underlyingNetwork: Network? = null
    private val networkLock = Any()
    private var networkGeneration = 0L
    private var networkQueries = DnsQueryGeneration()

    fun setActiveProxyDomain(domain: String?) {
        activeProxyDomain = domain?.let { stripBrackets(it).lowercase() }
    }

    /**
     * Pass `null` when VPN is stopped to revert to default resolution.
     */
    fun setUnderlyingNetwork(network: Network?) {
        updateUnderlyingNetwork(network, forceInvalidate = false)
    }

    /** Forces a new DNS generation when routes or DNS servers change while the
     * Android [Network] identity remains the same. */
    fun invalidateUnderlyingNetwork(network: Network?) {
        updateUnderlyingNetwork(network, forceInvalidate = true)
    }

    private fun updateUnderlyingNetwork(network: Network?, forceInvalidate: Boolean) {
        val retired = synchronized(networkLock) {
            if (!forceInvalidate && underlyingNetwork == network) return
            underlyingNetwork = network
            networkGeneration += 1
            cache.clear()
            networkQueries.also { networkQueries = DnsQueryGeneration() }
        }
        // Cancel outside the cache lock: cancellation releases platform DNS
        // signals and permits. It must not wait for the old 16-second timeout.
        retired.retire()
    }

    fun resolveAll(host: String): List<String> {
        val bare = stripBrackets(host)
        if (isIpAddress(bare)) return if (':' in bare) emptyList() else listOf(bare)

        val hostKey = bare.lowercase()
        val resolutionContext = captureResolutionContext()
        val key = CacheKey(resolutionContext.generation, hostKey)
        val now = SystemClock.elapsedRealtime()
        val isActive = activeProxyDomain == hostKey

        val entry = cache[key]
        if (entry != null && now < entry.expiry) {
            return if (isResolutionContextCurrent(resolutionContext)) entry.ips else emptyList()
        }

        // Active proxy with stale cache: return stale IPs immediately and refresh
        // in the background. Avoids blocking connections on the active proxy when
        // TTL expires; the stale entry stays in place so concurrent lookups
        // benefit and a failed refresh still has a fallback.
        if (entry != null && isActive) {
            refreshAsync(key, bare, resolutionContext)
            return if (isResolutionContextCurrent(resolutionContext)) entry.ips else emptyList()
        }

        val ips = resolveColdSingleFlight(key, bare, resolutionContext)
        if (!isResolutionContextCurrent(resolutionContext)) return emptyList()
        if (ips.isNotEmpty()) return ips

        // Resolution failed: fall back to stale IPs if available.
        return entry?.ips ?: emptyList()
    }

    fun resolveHost(host: String): String? = resolveAll(host).firstOrNull()

    /**
     * Cancellable DNS for transport setup. On Android 10+ this uses
     * [DnsResolver] with [CancellationSignal], so timeout/cancellation returns
     * immediately instead of waiting for a blocking libc/Binder resolver.
     * Android 7-9 use a bounded two-thread fallback whose caller is still
     * released at the deadline; an uncooperative legacy resolver can occupy at
     * most those two daemon workers.
     */
    suspend fun resolveAllAsync(
        host: String,
        timeoutMillis: Long,
        requireUnderlyingNetwork: Boolean = false
    ): List<String> {
        val bare = stripBrackets(host)
        if (isIpAddress(bare)) return if (':' in bare) emptyList() else listOf(bare)

        val hostKey = bare.lowercase()
        val resolutionContext = captureResolutionContext()
        // Never recurse into the VPN's default resolver during a network loss.
        if (requireUnderlyingNetwork && resolutionContext.network == null) return emptyList()
        val key = CacheKey(resolutionContext.generation, hostKey)
        val now = SystemClock.elapsedRealtime()
        val isActive = activeProxyDomain == hostKey
        val entry = cache[key]
        if (entry != null && now < entry.expiry) {
            return if (isResolutionContextCurrent(resolutionContext)) entry.ips else emptyList()
        }
        if (entry != null && isActive) {
            refreshAsync(key, bare, resolutionContext)
            return if (isResolutionContextCurrent(resolutionContext)) entry.ips else emptyList()
        }
        // The resolver is process-owned, not owned by the first flow. All flows
        // for the same host/network await one query, while cancellation or a
        // timeout only detaches that individual waiter.
        val shared = detachedResolution(key, bare, resolutionContext)
        val resolved = withTimeoutOrNull(timeoutMillis.coerceAtLeast(1L)) {
            shared.await()
        }.orEmpty()
        if (!isResolutionContextCurrent(resolutionContext)) return emptyList()
        return if (resolved.isNotEmpty()) resolved else entry?.ips ?: emptyList()
    }

    fun prewarm(host: String) {
        resolveAll(host)
    }

    fun cachedIPs(host: String): List<String>? {
        val bare = stripBrackets(host)
        if (isIpAddress(bare)) return if (':' in bare) emptyList() else listOf(bare)
        val context = captureResolutionContext()
        return cache[CacheKey(context.generation, bare.lowercase())]?.ips
    }

    fun isIpAddress(host: String): Boolean {
        val bare = stripBrackets(host)

        // Never call InetAddress on arbitrary domains here: that would trigger a
        // real DNS lookup and can recurse back into the VPN tunnel.
        if (ipv4Regex.matches(bare)) return true
        if (!bare.contains(':')) return false
        // IPv6 literals only contain hex digits, colons, dots (for IPv4-mapped
        // forms), and an optional `%scope` suffix. Reject anything else
        // before handing to InetAddress so a colon-bearing hostname (rare,
        // but legal in some intranet stacks) can never escape into a
        // synchronous DNS lookup.
        if (!ipv6LiteralForm.matches(bare)) return false

        return try {
            InetAddress.getByName(bare) is Inet6Address
        } catch (_: Exception) {
            false
        }
    }

    private fun stripBrackets(host: String): String {
        return if (host.startsWith("[") && host.endsWith("]")) {
            host.substring(1, host.length - 1)
        } else {
            host
        }
    }

    private fun refreshAsync(
        key: CacheKey,
        bare: String,
        resolutionContext: ResolutionContext
    ) {
        // A TTL boundary can be hit by many app connections at once. Deduplicate
        // refreshes per host and reuse one worker instead of spawning a DNS
        // thread/query for every caller.
        if (!refreshesInFlight.add(key)) return
        if (!resolutionPermits.tryAcquire()) {
            refreshesInFlight.remove(key)
            return
        }
        try {
            resolutionContext.queries.launch(onComplete = {
                refreshesInFlight.remove(key)
                resolutionPermits.release()
            }) {
                runCatching {
                    resolveAndCacheAsync(key, bare, DETACHED_RESOLUTION_TIMEOUT_MS, resolutionContext)
                }
            }
        } catch (_: RejectedExecutionException) {
            refreshesInFlight.remove(key)
            resolutionPermits.release()
        }
    }

    /** Coalesces simultaneous cold/expired lookups for one hostname. */
    private fun resolveColdSingleFlight(
        key: CacheKey,
        bare: String,
        resolutionContext: ResolutionContext
    ): List<String> {
        val mine = CompletableFuture<List<String>>()
        val existing = coldResolutionsInFlight.putIfAbsent(key, mine)
        if (existing != null) {
            return try {
                existing.get()
            } catch (_: Exception) {
                emptyList()
            }
        }
        if (!resolutionPermits.tryAcquire()) {
            coldResolutionsInFlight.remove(key, mine)
            mine.complete(emptyList())
            return emptyList()
        }

        return try {
            resolveAndCache(key, bare, resolutionContext).also(mine::complete)
        } catch (failure: Throwable) {
            mine.completeExceptionally(failure)
            throw failure
        } finally {
            coldResolutionsInFlight.remove(key, mine)
            resolutionPermits.release()
        }
    }

    private fun resolveAndCache(
        key: CacheKey,
        bare: String,
        resolutionContext: ResolutionContext
    ): List<String> {
        val ips = try {
            // Resolve through the underlying physical network when available,
            // bypassing the VPN tunnel.
            val network = resolutionContext.network
            val addresses = if (network != null) {
                network.getAllByName(bare)
            } else {
                InetAddress.getAllByName(bare)
            }
            addresses.filterIsInstance<java.net.Inet4Address>().mapNotNull { it.hostAddress }.distinct()
        } catch (e: Exception) {
            logger.warning("[DNS] Resolution failed for $bare")
            emptyList()
        }

        if (ips.isNotEmpty()) {
            cacheIfResolutionContextCurrent(
                key,
                CacheEntry(ips, SystemClock.elapsedRealtime() + DEFAULT_TTL_MS),
                resolutionContext
            )
        }

        return ips
    }

    private suspend fun resolveAndCacheAsync(
        key: CacheKey,
        bare: String,
        timeoutMillis: Long,
        resolutionContext: ResolutionContext
    ): List<String> {
        val addresses = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            withTimeoutOrNull(timeoutMillis.coerceAtLeast(1L)) {
                queryModern(bare, resolutionContext.network)
            }.orEmpty()
        } else {
            queryLegacy(bare, timeoutMillis.coerceAtLeast(1L), resolutionContext.network)
        }
        val ips = addresses.filterIsInstance<java.net.Inet4Address>().mapNotNull { it.hostAddress }.distinct()
        val cached = ips.isNotEmpty() && cacheIfResolutionContextCurrent(
            key,
            CacheEntry(ips, SystemClock.elapsedRealtime() + DEFAULT_TTL_MS),
            resolutionContext
        )
        if (!cached) {
            logger.warning("[DNS] Resolution failed or timed out for $bare")
        }
        return ips
    }

    private fun detachedResolution(
        key: CacheKey,
        bare: String,
        resolutionContext: ResolutionContext
    ): CompletableDeferred<List<String>> {
        asyncResolutionsInFlight[key]?.let { return it }
        val created = CompletableDeferred<List<String>>()
        val existing = asyncResolutionsInFlight.putIfAbsent(key, created)
        if (existing != null) return existing
        if (!resolutionPermits.tryAcquire()) {
            asyncResolutionsInFlight.remove(key, created)
            created.complete(emptyList())
            return created
        }

        try {
            resolutionContext.queries.launch(onComplete = {
                // Old waiters receive no address from the retired path, and a
                // cancelled-before-start job still releases its permit.
                created.complete(emptyList())
                asyncResolutionsInFlight.remove(key, created)
                resolutionPermits.release()
            }) {
                try {
                    created.complete(resolveAndCacheAsync(key, bare,
                        DETACHED_RESOLUTION_TIMEOUT_MS, resolutionContext))
                } catch (_: kotlinx.coroutines.CancellationException) {
                    created.complete(emptyList())
                } catch (failure: Throwable) {
                    created.completeExceptionally(failure)
                }
            }
        } catch (_: RejectedExecutionException) {
            asyncResolutionsInFlight.remove(key, created)
            created.complete(emptyList())
            resolutionPermits.release()
        }
        return created
    }

    @RequiresApi(Build.VERSION_CODES.Q)
    private suspend fun queryModern(
        bare: String,
        network: Network?
    ): List<InetAddress> =
        suspendCancellableCoroutine { continuation ->
            val cancellation = CancellationSignal()
            continuation.invokeOnCancellation { cancellation.cancel() }
            try {
                val resolver = if (Build.VERSION.SDK_INT >= 37) {
                    applicationContext?.let { context ->
                        DnsResolver(context, Looper.getMainLooper())
                    }
                } else {
                    @Suppress("DEPRECATION")
                    DnsResolver.getInstance()
                }
                if (resolver == null) {
                    continuation.resume(emptyList())
                    return@suspendCancellableCoroutine
                }
                resolver.query(
                    network,
                    bare,
                    DnsResolver.TYPE_A,
                    DnsResolver.FLAG_EMPTY,
                    directCallbackExecutor,
                    cancellation,
                    object : DnsResolver.Callback<List<InetAddress>> {
                        override fun onAnswer(answer: List<InetAddress>, rcode: Int) {
                            if (continuation.isActive) continuation.resume(answer)
                        }

                        override fun onError(error: DnsResolver.DnsException) {
                            if (continuation.isActive) continuation.resume(emptyList())
                        }
                    }
                )
            } catch (_: Throwable) {
                if (continuation.isActive) continuation.resume(emptyList())
            }
        }

    private suspend fun queryLegacy(
        bare: String,
        timeoutMillis: Long,
        network: Network?
    ): List<InetAddress> = suspendCancellableCoroutine { continuation ->
        val settled = AtomicBoolean(false)
        val timeoutRef = AtomicReference<ScheduledFuture<*>?>()
        val query = try {
            legacyResolverExecutor.submit {
                val answer = try {
                    if (network != null) network.getAllByName(bare).toList()
                    else InetAddress.getAllByName(bare).toList()
                } catch (_: Throwable) {
                    emptyList()
                }
                if (settled.compareAndSet(false, true)) {
                    timeoutRef.get()?.cancel(false)
                    if (continuation.isActive) continuation.resume(answer)
                }
            }
        } catch (_: RejectedExecutionException) {
            continuation.resume(emptyList())
            return@suspendCancellableCoroutine
        }
        val timeout = legacyTimeoutExecutor.schedule({
            if (settled.compareAndSet(false, true)) {
                query.cancel(true)
                if (query is Runnable) legacyResolverExecutor.remove(query)
                if (continuation.isActive) continuation.resume(emptyList())
            }
        }, timeoutMillis, TimeUnit.MILLISECONDS)
        timeoutRef.set(timeout)
        if (settled.get()) timeout.cancel(false)
        continuation.invokeOnCancellation {
            if (settled.compareAndSet(false, true)) {
                timeout.cancel(false)
                query.cancel(true)
                if (query is Runnable) legacyResolverExecutor.remove(query)
            }
        }
    }

    private fun captureResolutionContext(): ResolutionContext = synchronized(networkLock) {
        ResolutionContext(networkGeneration, underlyingNetwork, networkQueries)
    }

    private fun isResolutionContextCurrent(context: ResolutionContext): Boolean =
        synchronized(networkLock) {
            networkGeneration == context.generation && underlyingNetwork == context.network
        }

    /** Atomically couples the generation check and insertion with network invalidation. */
    private fun cacheIfResolutionContextCurrent(
        key: CacheKey,
        entry: CacheEntry,
        context: ResolutionContext
    ): Boolean = synchronized(networkLock) {
        if (networkGeneration != context.generation || underlyingNetwork != context.network) {
            return@synchronized false
        }
        cache[key] = entry
        true
    }
}
