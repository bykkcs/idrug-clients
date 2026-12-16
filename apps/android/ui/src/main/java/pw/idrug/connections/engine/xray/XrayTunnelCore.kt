package pw.idrug.connections.engine.xray

import android.net.TrafficStats
import android.os.Process
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import android.os.SystemClock
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import libXray.DialerController
import libXray.LibXray
import libXray.NetworkResolver
import pw.idrug.connections.engine.SocketProtector
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.util.DnsCache
import pw.idrug.connections.vpn.logging.IDrugDiagnostics

/** Owns the single process-wide libXray instance and loopback SOCKS endpoint. */
internal class XrayTunnelCore(context: android.content.Context) : pw.idrug.connections.engine.vpn.ProxyTunnelCore {
    override val choice = pw.idrug.connections.engine.vpn.ProxyCoreChoice.XRAY
    override val localCredentials = LocalProxyCredentials.create()
    private val executor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "idrug-xray-core").apply { isDaemon = true }
    }
    private val stopCallbacks = StopCompletionQueue()
    private val json = Json { ignoreUnknownKeys = true }
    private val configurationBuilder = XrayConfigurationBuilder(json)
    private val resources = pw.idrug.connections.engine.data.network.FullProfileResources(
        java.io.File(context.noBackupFilesDir, "full-profile-resources"))
    private val transition = XrayRuntimeTransition()
    @Volatile
    private var runtimeConfig: String? = null

    // Conversion through libXray is deterministic for one outbound but crosses
    // JNI and reparses a share link. Runtime rule/DNS updates reuse it.
    private var runtimeSourceConfiguration: ProxyConfiguration? = null
    private var runtimeProxyOutbound: JsonObject? = null
    private var runtimeResources: AutoCloseable? = null

    @Volatile
    private var localSocksPort: Int = 0
    @Volatile private var healthSocksPort: Int = 0

    @Volatile
    override var isReady: Boolean = false
        private set

    @Volatile
    private var baselineRxBytes: Long = 0L

    @Volatile
    private var baselineTxBytes: Long = 0L

    override fun start(
        configuration: ProxyConfiguration,
        options: XrayConfigurationOptions,
        routingDescriptor: String?,
        onStarted: () -> Unit,
        onFailure: (Throwable) -> Unit
    ) {
        executor.execute {
            var pendingResources: AutoCloseable? = null
            try {
                require(':' !in configuration.serverAddress) { "Сервер доступен только по IPv6" }
                pendingResources = resources.pin(configuration.fullProfile?.resourcesId)
                XrayAndroidPlatform.ensureRegistered()
                val convertedOutbound = if (configuration.fullProfile == null) convertOutbound(configuration) else null
                val port = reserveLoopbackPort()
                val healthPort = generateSequence { reserveLoopbackPort() }.first { it != port }
                val runtimeConfig = configuration.fullProfile?.let { full ->
                    FullProfileCompiler.build(full, resources.read(full.resourcesId), options, port, healthPort,
                        localCredentials, routingDescriptor)
                } ?: configurationBuilder.buildLocalSocks(
                    proxyOutbound = requireNotNull(convertedOutbound),
                    options = options,
                    listenPort = port,
                    routingDescriptor = routingDescriptor,
                    healthPort = healthPort,
                    credentials = localCredentials
                )
                this.runtimeConfig = runtimeConfig
                runtimeSourceConfiguration = configuration
                runtimeProxyOutbound = convertedOutbound
                LibXray.setNetworkDNS(XrayAndroidPlatform.resolver)
                invokeOrThrow(
                    method = "runXray",
                    payload = JsonObject(
                        mapOf("xrayJson" to JsonPrimitive(runtimeConfig))
                    )
                )
                waitForLoopbackListener(port)
                baselineRxBytes = uidRxBytes()
                baselineTxBytes = uidTxBytes()
                localSocksPort = port
                healthSocksPort = healthPort
                isReady = true
                runtimeResources = pendingResources
                pendingResources = null
                IDrugDiagnostics.mark(
                    "xray core ready version=${xrayVersion()} datapath=local-socks port=$port"
                )
                logDnsPolicy(options)
                onStarted()
            } catch (failure: Throwable) {
                isReady = false
                runCatching { invoke("stopXray") }
                runCatching { LibXray.resetDNS() }
                runtimeConfig = null
                runtimeSourceConfiguration = null
                runtimeProxyOutbound = null
                localSocksPort = 0
                runtimeResources?.close()
                runtimeResources = null
                IDrugDiagnostics.error("xray core start failed", failure)
                onFailure(failure)
            } finally {
                pendingResources?.close()
            }
        }
    }

    /**
     * The service lends packet ownership to this serialized executor until its
     * completion latch returns. No old HEV consumer survives a core generation.
     */
    override fun reconfigure(
        configuration: ProxyConfiguration,
        options: XrayConfigurationOptions,
        routingDescriptor: String?,
        quiescePackets: () -> Unit,
        resumePackets: () -> Unit,
        onComplete: () -> Unit,
        onFailure: (Throwable) -> Unit
    ) {
        if (!isReady || stopCallbacks.isStopping()) {
            onFailure(IllegalStateException("Xray is not ready"))
            return
        }
        executor.execute {
            if (!isReady || stopCallbacks.isStopping()) return@execute onFailure(
                IllegalStateException("Xray is stopping")
            )
            val oldConfig = runtimeConfig ?: return@execute onFailure(
                IllegalStateException("Xray runtime config is unavailable")
            )
            var pendingResources: AutoCloseable? = null
            try {
                pendingResources = resources.pin(configuration.fullProfile?.resourcesId)
                val port = localSocksPort
                val cachedSource = runtimeSourceConfiguration
                val convertedOutbound = if (configuration.fullProfile != null) null else if (
                    cachedSource != null && cachedSource.contentEquals(configuration)
                ) {
                    runtimeProxyOutbound ?: convertOutbound(configuration)
                } else {
                    convertOutbound(configuration)
                }
                val newConfig = configuration.fullProfile?.let { full ->
                    FullProfileCompiler.build(full, resources.read(full.resourcesId), options, port, healthSocksPort,
                        localCredentials, routingDescriptor)
                } ?: configurationBuilder.buildLocalSocks(
                    proxyOutbound = requireNotNull(convertedOutbound),
                    options = options,
                    listenPort = port,
                    routingDescriptor = routingDescriptor,
                    healthPort = healthSocksPort,
                    credentials = localCredentials
                )
                if (newConfig == oldConfig) {
                    onComplete()
                    return@execute
                }
                transition.replace(
                    quiesce = quiescePackets,
                    activate = {
                        isReady = false
                        invokeOrThrow("stopXray")
                        LibXray.setNetworkDNS(XrayAndroidPlatform.resolver)
                        invokeOrThrow("runXray", JsonObject(mapOf("xrayJson" to JsonPrimitive(newConfig))))
                        waitForLoopbackListener(port)
                        isReady = true
                    },
                    restore = {
                        isReady = false
                        invokeOrThrow("stopXray")
                        LibXray.setNetworkDNS(XrayAndroidPlatform.resolver)
                        invokeOrThrow("runXray", JsonObject(mapOf("xrayJson" to JsonPrimitive(oldConfig))))
                        waitForLoopbackListener(port)
                        isReady = true
                    },
                    resume = resumePackets
                )
                runtimeResources?.close()
                runtimeResources = pendingResources
                pendingResources = null
                runtimeConfig = newConfig
                runtimeSourceConfiguration = configuration
                runtimeProxyOutbound = convertedOutbound
                isReady = true
                IDrugDiagnostics.mark("xray core reconfigured generation=${transition.generation}")
                logDnsPolicy(options)
                onComplete()
            } catch (failure: Throwable) {
                IDrugDiagnostics.error("xray core reconfigure failed", failure)
                if (transition.phase == XrayRuntimeTransition.Phase.FAILED) isReady = false
                if (isReady) IDrugDiagnostics.warn("xray previous config retained")
                onFailure(failure)
            } finally {
                pendingResources?.close()
            }
        }
    }

    override fun recoverNetwork(prepareNetwork: () -> Unit, onComplete: () -> Unit, onFailure: (Throwable) -> Unit) {
        executor.execute {
            try {
                check(!stopCallbacks.isStopping()) { "Xray is stopping" }
                val config = checkNotNull(runtimeConfig) { "Xray runtime is unavailable" }
                isReady = false
                invokeOrThrow("stopXray")
                prepareNetwork()
                LibXray.setNetworkDNS(XrayAndroidPlatform.resolver)
                invokeOrThrow("runXray", JsonObject(mapOf("xrayJson" to JsonPrimitive(config))))
                waitForLoopbackListener(localSocksPort)
                waitForLoopbackListener(healthSocksPort)
                isReady = true
                onComplete()
            } catch (failure: Throwable) {
                isReady = false
                onFailure(failure)
            }
        }
    }

    override fun retireIdleTransports() {
        if (!isReady || stopCallbacks.isStopping()) return
        try {
            executor.execute {
                if (!isReady || stopCallbacks.isStopping()) return@execute
                runCatching { LibXray.retireIdleTransports() }
                    .onSuccess { retired ->
                        IDrugDiagnostics.mark("xray idle exit retiredClients=$retired activeStreams=preserved")
                    }
                    .onFailure { IDrugDiagnostics.error("Xray idle transport retirement failed", it) }
            }
        } catch (_: java.util.concurrent.RejectedExecutionException) {
            // The service was stopped after the receiver took its snapshot.
        }
    }

    override fun physicalNetworkAvailable(available: Boolean) { LibXray.setPhysicalNetworkAvailable(available) }

    override fun stop(onComplete: Runnable) {
        when (stopCallbacks.register(onComplete)) {
            StopCompletionQueue.Registration.ALREADY_STOPPED -> {
                onComplete.run()
                return
            }
            StopCompletionQueue.Registration.QUEUED -> return
            StopCompletionQueue.Registration.START_STOP -> Unit
        }
        executor.execute {
            try {
                isReady = false
                invokeOrThrow("stopXray")
            } catch (failure: Throwable) {
                IDrugDiagnostics.error("xray core stop failed", failure)
            } finally {
                runCatching { LibXray.resetDNS() }
                runtimeConfig = null
                runtimeSourceConfiguration = null
                runtimeProxyOutbound = null
                runtimeResources?.close()
                runtimeResources = null
                localSocksPort = 0
                val callbacks = stopCallbacks.complete()
                executor.shutdown()
                callbacks.forEach { callback ->
                    runCatching(callback::run)
                        .onFailure { IDrugDiagnostics.error("Xray stop callback failed", it) }
                }
            }
        }
    }

    override fun traffic(): Pair<Long, Long> =
        (uidRxBytes() - baselineRxBytes).coerceAtLeast(0L) to
            (uidTxBytes() - baselineTxBytes).coerceAtLeast(0L)

    override fun localProxyPort(): Int {
        val port = localSocksPort
        check(isReady && port in 1..65_535) { "Xray local SOCKS listener is unavailable" }
        return port
    }

    override fun healthProxyPort(): Int {
        check(isReady && healthSocksPort in 1..65_535)
        return healthSocksPort
    }

    fun localProxyConfiguration(source: ProxyConfiguration): ProxyConfiguration {
        val port = localSocksPort
        check(isReady && port in 1..65_535) { "Xray local SOCKS listener is unavailable" }
        return source.copy(
            serverAddress = LOOPBACK,
            serverPort = port.toUShort(),
            resolvedIP = LOOPBACK,
            encryption = "none",
            transport = "tcp",
            flow = null,
            security = "none",
            tls = null,
            reality = null,
            websocket = null,
            httpUpgrade = null,
            xhttp = null,
            grpc = null,
            muxEnabled = false,
            xudpEnabled = true,
            outboundProtocol = OutboundProtocol.SOCKS5,
            ssPassword = null,
            ssMethod = null,
            socks5Username = localCredentials.username,
            socks5Password = localCredentials.password,
            naiveUsername = null,
            naivePassword = null,
            naiveProtocol = null,
            trojanPassword = null,
            trojanTls = null,
            chain = null
        )
    }

    private fun reserveLoopbackPort(): Int = ServerSocket(
        0,
        1,
        InetAddress.getByName(LOOPBACK)
    ).use { socket -> socket.localPort }

    private fun waitForLoopbackListener(port: Int) {
        val deadline = SystemClock.elapsedRealtime() + LISTENER_TIMEOUT_MS
        var lastFailure: Throwable? = null
        while (SystemClock.elapsedRealtime() < deadline) {
            try {
                Socket().use { socket ->
                    socket.connect(InetSocketAddress(LOOPBACK, port), LISTENER_PROBE_TIMEOUT_MS)
                }
                return
            } catch (failure: Throwable) {
                lastFailure = failure
                Thread.sleep(LISTENER_POLL_MS)
            }
        }
        throw IllegalStateException("Xray SOCKS listener did not become ready", lastFailure)
    }

    private fun convertOutbound(configuration: ProxyConfiguration): JsonObject {
        return XrayOutboundConverter.convert(configuration)
    }

    private fun invokeOrThrow(
        method: String,
        payload: JsonObject = JsonObject(emptyMap())
    ): JsonObject {
        val response = invoke(method, payload)
        if (response["success"]?.jsonPrimitive?.booleanOrNull != true) {
            val message = response["error"]?.jsonPrimitive?.contentOrNull
                ?.takeIf(String::isNotBlank)
                ?: "libXray $method failed"
            error(message)
        }
        return response
    }

    private fun invoke(
        method: String,
        payload: JsonObject = JsonObject(emptyMap())
    ): JsonObject {
        val request = JsonObject(
            mapOf(
                "apiVersion" to JsonPrimitive(3),
                "method" to JsonPrimitive(method),
                "payload" to payload
            )
        )
        val encoded = request.toString()
        require(encoded.toByteArray(Charsets.UTF_8).size <= MAX_INVOKE_BYTES) {
            "The Xray request exceeds libXray's 16 MiB API limit"
        }
        val raw = LibXray.invoke(encoded)
        return json.parseToJsonElement(raw).jsonObject
    }

    private fun xrayVersion(): String = runCatching {
        invokeOrThrow("xrayVersion")["data"]?.jsonObject
            ?.get("version")?.jsonPrimitive?.contentOrNull
    }.getOrNull().orEmpty().ifBlank { "unknown" }

    private fun uidRxBytes(): Long = TrafficStats.getUidRxBytes(Process.myUid())
        .takeUnless { it == TrafficStats.UNSUPPORTED.toLong() }
        ?.coerceAtLeast(0L)
        ?: 0L

    private fun logDnsPolicy(options: XrayConfigurationOptions) {
        IDrugDiagnostics.mark(
            "xray DNS policy provider=${options.dnsProvider} real-dns=proxy " +
                "bootstrap=android-network hijack=${options.dnsHijackEnabled} " +
                "sniff=${options.trafficSniffingEnabled} ipv6=${options.ipv6Enabled} " +
                "routing=IPOnDemand"
        )
    }

    private fun uidTxBytes(): Long = TrafficStats.getUidTxBytes(Process.myUid())
        .takeUnless { it == TrafficStats.UNSUPPORTED.toLong() }
        ?.coerceAtLeast(0L)
        ?: 0L

    private companion object {
        const val MAX_INVOKE_BYTES = 16 * 1024 * 1024
        const val LOOPBACK = "127.0.0.1"
        const val LISTENER_TIMEOUT_MS = 2_000L
        const val LISTENER_PROBE_TIMEOUT_MS = 100
        const val LISTENER_POLL_MS = 20L
    }
}

/** libXray accumulates dialer controllers, so register exactly once per process. */
internal object XrayAndroidPlatform {
    private val registered = AtomicBoolean(false)

    val resolver = object : NetworkResolver {
        override fun lookupIP(host: String): String {
            val addresses = runCatching {
                runBlocking {
                    DnsCache.resolveAllAsync(host, 4_000L, requireUnderlyingNetwork = true)
                }
            }.getOrDefault(emptyList())
            // No domains or IPs in these diagnostics; all resolver results are
            // retained so Go can retry addresses and use family fallback.
            IDrugDiagnostics.mark(
                "network DNS result ipv4=${addresses.count { ':' !in it }} " +
                    "ipv6=${addresses.count { ':' in it }} failed=${addresses.isEmpty()}"
            )
            return addresses.joinToString("\n")
        }
    }

    val controller = object : DialerController {
        override fun protectFd(fd: Long): Boolean {
            if (fd !in 0..Int.MAX_VALUE.toLong()) return false
            return SocketProtector.protectXray(fd.toInt())
        }
    }

    fun ensureRegistered() {
        if (registered.get()) return
        synchronized(this) {
            if (registered.get()) return
            LibXray.enablePersistentFakeDNS()
            LibXray.registerDialerController(controller)
            registered.set(true)
        }
    }
}
