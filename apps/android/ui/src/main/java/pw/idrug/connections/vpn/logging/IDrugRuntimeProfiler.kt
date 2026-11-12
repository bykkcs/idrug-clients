package pw.idrug.connections.vpn.logging

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.TrafficStats
import android.os.BatteryManager
import android.os.Build
import android.os.Debug
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.max

/**
 * Low-overhead, privacy-safe runtime profiler used by exported diagnostics.
 *
 * The profiler is opt-in and follows [IDrugDiagnostics]. It keeps at most 3,600
 * adaptively spaced samples in memory, never writes to disk by itself, and records only
 * aggregate counters. Hosts, package names, profile names, addresses and user
 * identifiers are deliberately absent from this API.
 */
object IDrugRuntimeProfiler {
    private const val MAX_SAMPLES = 3_600
    private const val EXPENSIVE_SAMPLE_INTERVAL = 5

    private val enabled = AtomicBoolean(false)
    private val samplingGeneration = AtomicLong()
    private val sampleLock = Any()
    private val samples = ArrayDeque<RuntimeProfileSample>(MAX_SAMPLES + 1)
    private val executor = Executors.newSingleThreadScheduledExecutor { runnable ->
        Thread(runnable, "idrug-runtime-profiler").apply {
            isDaemon = true
            priority = Thread.MIN_PRIORITY
        }
    }
    private var samplingTask: ScheduledFuture<*>? = null
    private var applicationContext: Context? = null
    private var sampleSequence = 0L

    private val tunPacketsUp = AtomicLong()
    private val tunBytesUp = AtomicLong()
    private val tunPacketsDown = AtomicLong()
    private val tunBytesDown = AtomicLong()
    private val tcpOpened = AtomicLong()
    private val tcpClosed = AtomicLong()
    private val tcpActive = AtomicInteger()
    private val tcpPeak = AtomicInteger()
    private val udpOpened = AtomicLong()
    private val udpClosed = AtomicLong()
    private val udpActive = AtomicInteger()
    private val udpPeak = AtomicInteger()
    private val dnsQueries = AtomicLong()
    private val dnsIntercepted = AtomicLong()
    private val quicBlocked = AtomicLong()
    private val realityAttempts = AtomicLong()
    private val realitySuccesses = AtomicLong()
    private val realityFailures = AtomicLong()
    private val realityCancellations = AtomicLong()
    private val realityRetries = AtomicLong()
    private val realityActive = AtomicInteger()
    private val realityPeak = AtomicInteger()
    private val muxSessionsOpened = AtomicLong()
    private val muxSessionsClosed = AtomicLong()
    private val muxSessionsReused = AtomicLong()
    private val muxSessionActive = AtomicInteger()
    private val muxSessionPeak = AtomicInteger()
    private val muxPhysicalOpened = AtomicLong()
    private val muxPhysicalClosed = AtomicLong()
    private val muxPhysicalActive = AtomicInteger()
    private val muxPhysicalPeak = AtomicInteger()
    private val muxFailures = AtomicLong()
    private val restartNetwork = AtomicLong()
    private val restartRouting = AtomicLong()
    private val restartSettings = AtomicLong()
    private val restartApplications = AtomicLong()
    private val restartCertificates = AtomicLong()
    private val restartConfiguration = AtomicLong()
    private val networkAvailable = AtomicLong()
    private val networkLost = AtomicLong()
    private val networkCapabilities = AtomicLong()
    private val networkLinkProperties = AtomicLong()
    private val networkMeaningfulChanges = AtomicLong()
    private val networkCallbacksActive = AtomicInteger()
    private val networkCallbacksPeak = AtomicInteger()
    private val readerStarts = AtomicLong()
    private val readerStops = AtomicLong()
    private val readersActive = AtomicInteger()
    private val readersPeak = AtomicInteger()
    private val tunZeroReadBackoffs = AtomicLong()
    private val tcpSelectorEmptyYields = AtomicLong()
    private val udpSelectorEmptyYields = AtomicLong()
    private val vpnStarts = AtomicLong()
    private val vpnStops = AtomicLong()
    private val vpnConnected = AtomicBoolean(false)
    private val vpnConnectedAtElapsedMs = AtomicLong(0L)

    @Volatile private var cachedBattery = BatterySnapshot()
    @Volatile private var cachedNetwork = RuntimeNetworkSnapshot()

    fun initialize(context: Context) {
        applicationContext = context.applicationContext
    }

    @Synchronized
    fun setEnabled(value: Boolean) {
        if (enabled.getAndSet(value) == value) return
        val generation = samplingGeneration.incrementAndGet()
        synchronized(sampleLock) {
            samplingTask?.cancel(false)
            samplingTask = null
            samples.clear()
            sampleSequence = 0L
        }
        resetCounters()
        if (value) {
            // Never perform Binder/Keystore-style sampling from the UI toggle.
            samplingTask = executor.schedule({ sampleAndReschedule(generation) }, 0, TimeUnit.MILLISECONDS)
        }
    }

    private fun sampleAndReschedule(generation: Long) {
        if (!enabled.get() || samplingGeneration.get() != generation) return
        runCatching { capture(generation) }
        synchronized(this) {
            if (!enabled.get() || samplingGeneration.get() != generation) return
            val interactive = synchronized(sampleLock) { samples.lastOrNull()?.interactive } ?: false
            val delay = RuntimeSamplingPolicy.intervalMillis(interactive, vpnConnected.get())
            samplingTask = executor.schedule({ sampleAndReschedule(generation) }, delay, TimeUnit.MILLISECONDS)
        }
    }

    internal fun snapshot(): RuntimeProfileSnapshot = RuntimeProfileSnapshot(
        enabled = enabled.get(),
        capturedAtElapsedMs = SystemClock.elapsedRealtime(),
        counters = counters(),
        samples = synchronized(sampleLock) { samples.toList() }
    )

    fun recordTunUpload(packetCount: Int, byteCount: Long) {
        if (!enabled.get()) return
        tunPacketsUp.addAndGet(packetCount.coerceAtLeast(0).toLong())
        tunBytesUp.addAndGet(byteCount.coerceAtLeast(0L))
    }

    fun recordTunDownload(byteCount: Int) {
        if (!enabled.get()) return
        tunPacketsDown.incrementAndGet()
        tunBytesDown.addAndGet(byteCount.coerceAtLeast(0).toLong())
    }

    fun recordTcpOpened() {
        if (!enabled.get()) return
        tcpOpened.incrementAndGet()
        updateGauge(tcpActive, tcpPeak, 1)
    }

    fun recordTcpClosed() {
        if (!enabled.get()) return
        tcpClosed.incrementAndGet()
        decrementGauge(tcpActive)
    }

    fun recordUdpOpened() {
        if (!enabled.get()) return
        udpOpened.incrementAndGet()
        updateGauge(udpActive, udpPeak, 1)
    }

    fun recordUdpClosed() {
        if (!enabled.get()) return
        udpClosed.incrementAndGet()
        decrementGauge(udpActive)
    }

    fun recordDnsQuery(intercepted: Boolean) {
        if (!enabled.get()) return
        dnsQueries.incrementAndGet()
        if (intercepted) dnsIntercepted.incrementAndGet()
    }

    fun recordQuicBlocked() {
        if (enabled.get()) quicBlocked.incrementAndGet()
    }

    fun recordRealityAttempt() {
        if (enabled.get()) realityAttempts.incrementAndGet()
    }

    fun recordRealitySuccess() {
        if (!enabled.get()) return
        realitySuccesses.incrementAndGet()
        updateGauge(realityActive, realityPeak, 1)
    }

    fun recordRealityFailure() {
        if (enabled.get()) realityFailures.incrementAndGet()
    }

    fun recordRealityCancellation() {
        if (enabled.get()) realityCancellations.incrementAndGet()
    }

    fun recordRealityRetry() {
        if (enabled.get()) realityRetries.incrementAndGet()
    }

    fun recordRealityClosed() {
        if (enabled.get()) decrementGauge(realityActive)
    }

    fun recordMuxSessionOpened() {
        if (!enabled.get()) return
        muxSessionsOpened.incrementAndGet()
        updateGauge(muxSessionActive, muxSessionPeak, 1)
    }

    fun recordMuxSessionClosed() {
        if (!enabled.get()) return
        muxSessionsClosed.incrementAndGet()
        decrementGauge(muxSessionActive)
    }

    fun recordMuxSessionReused() {
        if (enabled.get()) muxSessionsReused.incrementAndGet()
    }

    fun recordMuxPhysicalOpened() {
        if (!enabled.get()) return
        muxPhysicalOpened.incrementAndGet()
        updateGauge(muxPhysicalActive, muxPhysicalPeak, 1)
    }

    fun recordMuxPhysicalClosed() {
        if (!enabled.get()) return
        muxPhysicalClosed.incrementAndGet()
        decrementGauge(muxPhysicalActive)
    }

    fun recordMuxFailure() {
        if (enabled.get()) muxFailures.incrementAndGet()
    }

    fun recordRestart(reason: RestartReason) {
        if (!enabled.get()) return
        when (reason) {
            RestartReason.NETWORK -> restartNetwork.incrementAndGet()
            RestartReason.ROUTING -> restartRouting.incrementAndGet()
            RestartReason.SETTINGS -> restartSettings.incrementAndGet()
            RestartReason.APPLICATIONS -> restartApplications.incrementAndGet()
            RestartReason.CERTIFICATES -> restartCertificates.incrementAndGet()
            RestartReason.CONFIGURATION -> restartConfiguration.incrementAndGet()
        }
    }

    fun recordNetworkCallback(type: NetworkCallbackType) {
        if (!enabled.get()) return
        when (type) {
            NetworkCallbackType.AVAILABLE -> networkAvailable.incrementAndGet()
            NetworkCallbackType.LOST -> networkLost.incrementAndGet()
            NetworkCallbackType.CAPABILITIES -> networkCapabilities.incrementAndGet()
            NetworkCallbackType.LINK_PROPERTIES -> networkLinkProperties.incrementAndGet()
        }
    }

    fun recordMeaningfulNetworkChange() {
        if (enabled.get()) networkMeaningfulChanges.incrementAndGet()
    }

    fun recordNetworkCallbackRegistered() {
        if (enabled.get()) updateGauge(networkCallbacksActive, networkCallbacksPeak, 1)
    }

    fun recordNetworkCallbackUnregistered() {
        if (enabled.get()) decrementGauge(networkCallbacksActive)
    }

    fun recordReaderStarted() {
        if (!enabled.get()) return
        readerStarts.incrementAndGet()
        updateGauge(readersActive, readersPeak, 1)
    }

    fun recordReaderStopped() {
        if (!enabled.get()) return
        readerStops.incrementAndGet()
        decrementGauge(readersActive)
    }

    /** Counts guarded idle paths only; no packet content or endpoint is recorded. */
    fun recordTunZeroReadBackoff() {
        if (enabled.get()) tunZeroReadBackoffs.incrementAndGet()
    }

    fun recordTcpSelectorEmptyYield() {
        if (enabled.get()) tcpSelectorEmptyYields.incrementAndGet()
    }

    fun recordUdpSelectorEmptyYield() {
        if (enabled.get()) udpSelectorEmptyYields.incrementAndGet()
    }

    fun recordVpnConnected() {
        if (enabled.get()) vpnStarts.incrementAndGet()
        vpnConnected.set(true)
        vpnConnectedAtElapsedMs.set(SystemClock.elapsedRealtime())
    }

    fun recordVpnStopped() {
        if (enabled.get()) vpnStops.incrementAndGet()
        vpnConnected.set(false)
        vpnConnectedAtElapsedMs.set(0L)
    }

    private fun capture(generation: Long) {
        val context = applicationContext ?: return
        val nowElapsed = SystemClock.elapsedRealtime()
        val runtime = Runtime.getRuntime()
        val powerManager = context.getSystemService(PowerManager::class.java)
        val expensive = sampleSequence % EXPENSIVE_SAMPLE_INTERVAL == 0L
        if (expensive) cachedBattery = readBattery(context)
        if (expensive) cachedNetwork = readNetwork(context)
        val network = cachedNetwork
        val gc = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && expensive) {
            readGcStats()
        } else {
            synchronized(sampleLock) { samples.lastOrNull()?.let { GcSnapshot(it.gcCount, it.gcTimeMs, it.blockingGcCount) } }
                ?: GcSnapshot()
        }
        val connectedAt = vpnConnectedAtElapsedMs.get()
        val sample = RuntimeProfileSample(
            elapsedRealtimeMs = nowElapsed,
            processCpuTimeMs = Process.getElapsedCpuTime().coerceAtLeast(0L),
            heapUsedBytes = (runtime.totalMemory() - runtime.freeMemory()).coerceAtLeast(0L),
            nativeHeapBytes = Debug.getNativeHeapAllocatedSize().coerceAtLeast(0L),
            threadCount = Thread.activeCount().coerceAtLeast(1),
            gcCount = gc.count,
            gcTimeMs = gc.timeMs,
            blockingGcCount = gc.blockingCount,
            uidRxBytes = safeTraffic(TrafficStats.getUidRxBytes(Process.myUid())),
            uidTxBytes = safeTraffic(TrafficStats.getUidTxBytes(Process.myUid())),
            batteryCurrentUa = cachedBattery.currentUa,
            batteryChargeCounterUah = cachedBattery.chargeCounterUah,
            batteryVoltageMv = cachedBattery.voltageMv,
            batteryPercent = cachedBattery.percent,
            batteryTemperatureDeciC = cachedBattery.temperatureDeciC,
            batteryCharging = cachedBattery.charging,
            powerSave = powerManager?.isPowerSaveMode ?: false,
            deviceIdle = powerManager?.isDeviceIdleMode ?: false,
            interactive = powerManager?.isInteractive ?: false,
            thermalStatus = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                powerManager?.currentThermalStatus?.coerceIn(0, 6)
            } else null,
            network = network,
            vpnConnected = vpnConnected.get(),
            vpnUptimeMs = if (connectedAt > 0L) (nowElapsed - connectedAt).coerceAtLeast(0L) else 0L,
            counters = counters()
        )
        synchronized(sampleLock) {
            if (!enabled.get() || samplingGeneration.get() != generation) return
            samples.addLast(sample)
            while (samples.size > MAX_SAMPLES) samples.removeFirst()
            sampleSequence++
        }
    }

    private fun readBattery(context: Context): BatterySnapshot {
        val manager = context.getSystemService(BatteryManager::class.java)
        val intent = runCatching {
            context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        }.getOrNull()
        val status = intent?.getIntExtra(BatteryManager.EXTRA_STATUS, BatteryManager.BATTERY_STATUS_UNKNOWN)
        return BatterySnapshot(
            currentUa = manager.safeProperty(BatteryManager.BATTERY_PROPERTY_CURRENT_NOW),
            chargeCounterUah = manager.safeProperty(BatteryManager.BATTERY_PROPERTY_CHARGE_COUNTER),
            voltageMv = intent?.getIntExtra(BatteryManager.EXTRA_VOLTAGE, Int.MIN_VALUE)
                ?.takeUnless { it == Int.MIN_VALUE },
            percent = manager.safeProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)?.takeIf { it in 0..100 },
            temperatureDeciC = intent?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, Int.MIN_VALUE)
                ?.takeIf { it in -500..1_500 },
            charging = status?.let {
                it == BatteryManager.BATTERY_STATUS_CHARGING || it == BatteryManager.BATTERY_STATUS_FULL
            }
        )
    }

    private fun BatteryManager?.safeProperty(id: Int): Int? = runCatching {
        this?.getIntProperty(id)?.takeUnless { it == Int.MIN_VALUE }
    }.getOrNull()

    private fun readNetwork(context: Context): RuntimeNetworkSnapshot {
        val manager = context.getSystemService(ConnectivityManager::class.java)
            ?: return RuntimeNetworkSnapshot()
        val candidates = runCatching { manager.allNetworks.toList() }.getOrDefault(emptyList())
        val capabilities = candidates.mapNotNull { network ->
            manager.getNetworkCapabilities(network)
        }.filterNot { it.hasTransport(NetworkCapabilities.TRANSPORT_VPN) }
            .filter { it.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) }
            .maxByOrNull { caps ->
                (if (caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)) 100 else 0) +
                    (if (caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) 30 else 0) +
                    (if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) 20 else 0) +
                    (if (caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) 10 else 0)
            }
        return RuntimeNetworkSnapshot(
            wifi = capabilities?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true,
            cellular = capabilities?.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) == true,
            ethernet = capabilities?.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) == true,
            validated = capabilities?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true,
            metered = runCatching { manager.isActiveNetworkMetered }.getOrNull()
        )
    }

    private fun readGcStats(): GcSnapshot {
        val stats = runCatching { Debug.getRuntimeStats() }.getOrDefault(emptyMap())
        fun value(key: String): Long = stats[key]?.toLongOrNull()?.coerceAtLeast(0L) ?: 0L
        return GcSnapshot(
            count = value("art.gc.gc-count"),
            timeMs = value("art.gc.gc-time"),
            blockingCount = value("art.gc.blocking-gc-count")
        )
    }

    private fun counters() = RuntimeCounters(
        tunPacketsUp.get(), tunBytesUp.get(), tunPacketsDown.get(), tunBytesDown.get(),
        tcpOpened.get(), tcpClosed.get(), tcpActive.get(), tcpPeak.get(),
        udpOpened.get(), udpClosed.get(), udpActive.get(), udpPeak.get(),
        dnsQueries.get(), dnsIntercepted.get(), quicBlocked.get(),
        realityAttempts.get(), realitySuccesses.get(), realityFailures.get(), realityCancellations.get(), realityRetries.get(),
        realityActive.get(), realityPeak.get(),
        muxSessionsOpened.get(), muxSessionsClosed.get(), muxSessionsReused.get(),
        muxSessionActive.get(), muxSessionPeak.get(),
        muxPhysicalOpened.get(), muxPhysicalClosed.get(), muxPhysicalActive.get(), muxPhysicalPeak.get(), muxFailures.get(),
        restartNetwork.get(), restartRouting.get(), restartSettings.get(), restartApplications.get(),
        restartCertificates.get(), restartConfiguration.get(),
        networkAvailable.get(), networkLost.get(), networkCapabilities.get(), networkLinkProperties.get(),
        networkMeaningfulChanges.get(), networkCallbacksActive.get(), networkCallbacksPeak.get(),
        readerStarts.get(), readerStops.get(), readersActive.get(), readersPeak.get(),
        vpnStarts.get(), vpnStops.get(),
        tunZeroReadBackoffs.get(), tcpSelectorEmptyYields.get(), udpSelectorEmptyYields.get()
    )

    private fun resetCounters() {
        listOf(
            tunPacketsUp, tunBytesUp, tunPacketsDown, tunBytesDown, tcpOpened, tcpClosed,
            udpOpened, udpClosed, dnsQueries, dnsIntercepted, quicBlocked, realityAttempts,
            realitySuccesses, realityFailures, realityCancellations, realityRetries, restartNetwork, restartRouting,
            muxSessionsOpened, muxSessionsClosed, muxSessionsReused, muxPhysicalOpened, muxPhysicalClosed, muxFailures,
            restartSettings, restartApplications, restartCertificates, restartConfiguration,
            networkAvailable, networkLost, networkCapabilities, networkLinkProperties,
            networkMeaningfulChanges, readerStarts, readerStops, vpnStarts, vpnStops,
            tunZeroReadBackoffs, tcpSelectorEmptyYields, udpSelectorEmptyYields
        ).forEach { it.set(0L) }
        listOf(
            tcpActive, tcpPeak, udpActive, udpPeak, realityActive, realityPeak,
            muxSessionActive, muxSessionPeak, muxPhysicalActive, muxPhysicalPeak,
            networkCallbacksActive, networkCallbacksPeak, readersActive, readersPeak
        ).forEach { it.set(0) }
        cachedBattery = BatterySnapshot()
    }

    private fun updateGauge(current: AtomicInteger, peak: AtomicInteger, delta: Int) {
        val value = current.addAndGet(delta)
        while (true) {
            val oldPeak = peak.get()
            if (value <= oldPeak || peak.compareAndSet(oldPeak, value)) return
        }
    }

    private fun decrementGauge(gauge: AtomicInteger) {
        while (true) {
            val value = gauge.get()
            if (value <= 0 || gauge.compareAndSet(value, value - 1)) return
        }
    }

    private fun safeTraffic(value: Long): Long = if (value == TrafficStats.UNSUPPORTED.toLong()) 0L else max(0L, value)

    enum class RestartReason { NETWORK, ROUTING, SETTINGS, APPLICATIONS, CERTIFICATES, CONFIGURATION }
    enum class NetworkCallbackType { AVAILABLE, LOST, CAPABILITIES, LINK_PROPERTIES }

    private data class BatterySnapshot(
        val currentUa: Int? = null,
        val chargeCounterUah: Int? = null,
        val voltageMv: Int? = null,
        val percent: Int? = null,
        val temperatureDeciC: Int? = null,
        val charging: Boolean? = null
    )

    private data class GcSnapshot(
        val count: Long = 0L,
        val timeMs: Long = 0L,
        val blockingCount: Long = 0L
    )
}

internal data class RuntimeProfileSnapshot(
    val enabled: Boolean,
    val capturedAtElapsedMs: Long,
    val counters: RuntimeCounters,
    val samples: List<RuntimeProfileSample>
) {
    companion object {
        fun empty() = RuntimeProfileSnapshot(false, 0L, RuntimeCounters(), emptyList())
    }
}

internal data class RuntimeProfileSample(
    val elapsedRealtimeMs: Long,
    val processCpuTimeMs: Long,
    val heapUsedBytes: Long,
    val nativeHeapBytes: Long,
    val threadCount: Int,
    val gcCount: Long,
    val gcTimeMs: Long,
    val blockingGcCount: Long,
    val uidRxBytes: Long,
    val uidTxBytes: Long,
    val batteryCurrentUa: Int?,
    val batteryChargeCounterUah: Int?,
    val batteryVoltageMv: Int?,
    val batteryPercent: Int?,
    val batteryTemperatureDeciC: Int?,
    val batteryCharging: Boolean?,
    val powerSave: Boolean,
    val deviceIdle: Boolean,
    val interactive: Boolean,
    val thermalStatus: Int?,
    val network: RuntimeNetworkSnapshot,
    val vpnConnected: Boolean,
    val vpnUptimeMs: Long,
    val counters: RuntimeCounters
)

internal data class RuntimeNetworkSnapshot(
    val wifi: Boolean = false,
    val cellular: Boolean = false,
    val ethernet: Boolean = false,
    val validated: Boolean = false,
    val metered: Boolean? = null
)

internal data class RuntimeCounters(
    val tunPacketsUp: Long = 0L,
    val tunBytesUp: Long = 0L,
    val tunPacketsDown: Long = 0L,
    val tunBytesDown: Long = 0L,
    val tcpOpened: Long = 0L,
    val tcpClosed: Long = 0L,
    val tcpActive: Int = 0,
    val tcpPeak: Int = 0,
    val udpOpened: Long = 0L,
    val udpClosed: Long = 0L,
    val udpActive: Int = 0,
    val udpPeak: Int = 0,
    val dnsQueries: Long = 0L,
    val dnsIntercepted: Long = 0L,
    val quicBlocked: Long = 0L,
    val realityAttempts: Long = 0L,
    val realitySuccesses: Long = 0L,
    val realityFailures: Long = 0L,
    val realityCancellations: Long = 0L,
    val realityRetries: Long = 0L,
    val realityActive: Int = 0,
    val realityPeak: Int = 0,
    val muxSessionsOpened: Long = 0L,
    val muxSessionsClosed: Long = 0L,
    val muxSessionsReused: Long = 0L,
    val muxSessionActive: Int = 0,
    val muxSessionPeak: Int = 0,
    val muxPhysicalOpened: Long = 0L,
    val muxPhysicalClosed: Long = 0L,
    val muxPhysicalActive: Int = 0,
    val muxPhysicalPeak: Int = 0,
    val muxFailures: Long = 0L,
    val restartNetwork: Long = 0L,
    val restartRouting: Long = 0L,
    val restartSettings: Long = 0L,
    val restartApplications: Long = 0L,
    val restartCertificates: Long = 0L,
    val restartConfiguration: Long = 0L,
    val networkAvailable: Long = 0L,
    val networkLost: Long = 0L,
    val networkCapabilities: Long = 0L,
    val networkLinkProperties: Long = 0L,
    val networkMeaningfulChanges: Long = 0L,
    val networkCallbacksActive: Int = 0,
    val networkCallbacksPeak: Int = 0,
    val readerStarts: Long = 0L,
    val readerStops: Long = 0L,
    val readersActive: Int = 0,
    val readersPeak: Int = 0,
    val vpnStarts: Long = 0L,
    val vpnStops: Long = 0L,
    val tunZeroReadBackoffs: Long = 0L,
    val tcpSelectorEmptyYields: Long = 0L,
    val udpSelectorEmptyYields: Long = 0L
)
