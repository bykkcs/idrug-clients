package pw.idrug.connections.diagnostics

import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.BatteryManager
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import pw.idrug.connections.engine.util.LogBuffer
import java.io.File
import java.io.ByteArrayOutputStream
import java.io.FileOutputStream
import java.io.FilterOutputStream
import java.io.IOException
import java.io.OutputStream
import java.nio.charset.StandardCharsets
import java.util.Locale
import java.util.Date
import java.util.TimeZone
import java.text.SimpleDateFormat
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.connection.ConnectionController
import pw.idrug.connections.vpn.logging.IDrugRuntimeProfiler
import pw.idrug.connections.vpn.logging.DiagnosticJournal
import pw.idrug.connections.vpn.logging.DiagnosticEventCode
import pw.idrug.connections.vpn.logging.DiagnosticFailure
import pw.idrug.connections.vpn.logging.DiagnosticProcess
import pw.idrug.connections.vpn.logging.DiagnosticSeverity
import pw.idrug.connections.vpn.logging.RuntimeCounters
import pw.idrug.connections.vpn.logging.RuntimeProfileSnapshot

/**
 * Creates a small, shareable diagnostics archive in app-private cache storage.
 *
 * The exporter deliberately never reads preferences, account data, profiles,
 * installed packages, Android identifiers or the system log. VPN metadata is
 * limited to lifecycle state and aggregate byte counters. LogBuffer messages
 * pass through an allowlist: arbitrary text and values are discarded instead
 * of relying on a best-effort secret blacklist.
 *
 * Callers must share the returned [File] through a narrowly scoped
 * `FileProvider` URI and a temporary read grant. File I/O runs on Dispatchers.IO.
 */
object DiagnosticExporter {
    private const val ARCHIVE_DIRECTORY = "diagnostics"
    private const val ARCHIVE_PREFIX = "idrug-diagnostics-"
    private const val ARCHIVE_SUFFIX = ".zip"
    private const val TEMP_SUFFIX = ".tmp"

    // A one-hour profile contains up to 3,600 aggregate samples. Keep enough
    // room for the JSON before ZIP compression and for the redacted log ring.
    internal const val MAX_ARCHIVE_BYTES = 8 * 1024 * 1024L
    private const val MAX_RUNTIME_PROFILE_BYTES = 8 * 1024 * 1024
    internal const val MAX_LOG_BYTES = 512 * 1024
    internal const val MAX_LOG_ENTRIES = 5_000
    internal const val MAX_ARCHIVE_FILES = 3

    private const val MAX_RAW_LOG_CHARS = 4 * 1024
    private const val MAX_SAFE_TERMS = 16
    private const val MAX_SAFE_METRICS = 12
    private const val MAX_SAFE_EXCEPTIONS = 2
    private const val MAX_DEVICE_LABEL_CHARS = 48
    private const val MAX_VERSION_LABEL_CHARS = 32
    private const val MAX_LOG_AGE_MS = 24L * 60L * 60L * 1000L

    private val archiveLock = Any()

    /**
     * Captures a safe snapshot and creates an archive suitable for FileProvider.
     * Cancellation is propagated rather than converted into a failed Result.
     */
    suspend fun export(
        context: Context,
        connectionController: ConnectionController
    ): Result<File> = withContext(Dispatchers.IO) {
        try {
            val appContext = context.applicationContext
            val traffic = connectionController.traffic()
            val metadata = captureMetadata(
                context = appContext,
                vpnState = connectionController.state().name,
                downloadedBytes = traffic.downloadedBytes,
                uploadedBytes = traffic.uploadedBytes,
                lastErrorCategory = classifyVpnFailure(connectionController.lastError)
            )
            val file = synchronized(archiveLock) {
                writeArchive(
                    directory = File(appContext.cacheDir, ARCHIVE_DIRECTORY),
                    metadata = metadata,
                    entries = LogBuffer.fetchLogs(),
                    nowMillis = System.currentTimeMillis(),
                    runtimeProfile = IDrugRuntimeProfiler.snapshot(),
                    journalBytes = DiagnosticJournal.exportBytes(appContext)
                )
            }
            Result.success(file)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Exception) {
            Result.failure(failure)
        }
    }

    private fun captureMetadata(
        context: Context,
        vpnState: String,
        downloadedBytes: Long,
        uploadedBytes: Long,
        lastErrorCategory: String? = null
    ): SafeMetadata {
        val powerManager = runCatching {
            context.getSystemService(PowerManager::class.java)
        }.getOrNull()
        val batteryPercent = runCatching {
            context.getSystemService(BatteryManager::class.java)
                ?.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
                ?.takeIf { it in 0..100 }
        }.getOrNull()
        val batteryIntent = runCatching {
            context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        }.getOrNull()
        val batteryTemperatureDeciC = batteryIntent
            ?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, Int.MIN_VALUE)
            ?.takeIf { it in -500..1_500 }
        val batteryStatus = batteryIntent
            ?.getIntExtra(BatteryManager.EXTRA_STATUS, BatteryManager.BATTERY_STATUS_UNKNOWN)
        val batteryCharging = batteryStatus?.let {
            it == BatteryManager.BATTERY_STATUS_CHARGING ||
                it == BatteryManager.BATTERY_STATUS_FULL
        }
        val connectivityManager = runCatching {
            context.getSystemService(ConnectivityManager::class.java)
        }.getOrNull()
        val capabilities = runCatching {
            connectivityManager?.activeNetwork?.let(connectivityManager::getNetworkCapabilities)
        }.getOrNull()
        val runtime = Runtime.getRuntime()

        return SafeMetadata(
            createdAtEpochMs = System.currentTimeMillis(),
            versionName = safeLabel(BuildConfig.VERSION_NAME, MAX_VERSION_LABEL_CHARS),
            versionCode = BuildConfig.VERSION_CODE,
            debugBuild = BuildConfig.DEBUG,
            manufacturer = safeLabel(Build.MANUFACTURER, MAX_DEVICE_LABEL_CHARS),
            model = safeLabel(Build.MODEL, MAX_DEVICE_LABEL_CHARS),
            sdk = Build.VERSION.SDK_INT,
            abi = safeLabel(Build.SUPPORTED_ABIS.firstOrNull().orEmpty(), MAX_DEVICE_LABEL_CHARS),
            processUptimeMs = (SystemClock.elapsedRealtime() -
                android.os.Process.getStartElapsedRealtime()).coerceAtLeast(0L),
            heapUsedBytes = (runtime.totalMemory() - runtime.freeMemory()).coerceAtLeast(0L),
            heapMaxBytes = runtime.maxMemory().coerceAtLeast(0L),
            availableProcessors = runtime.availableProcessors().coerceAtLeast(1),
            powerSaveMode = powerManager?.isPowerSaveMode ?: false,
            deviceIdleMode = powerManager?.isDeviceIdleMode ?: false,
            interactive = powerManager?.isInteractive ?: false,
            thermalStatus = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                powerManager?.currentThermalStatus?.coerceIn(0, 6)
            } else {
                null
            },
            batteryPercent = batteryPercent,
            batteryTemperatureDeciC = batteryTemperatureDeciC,
            batteryCharging = batteryCharging,
            networkMetered = runCatching {
                connectivityManager?.isActiveNetworkMetered
            }.getOrNull(),
            hasWifi = capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI),
            hasCellular = capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR),
            hasEthernet = capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET),
            hasVpnTransport = capabilities.hasTransport(NetworkCapabilities.TRANSPORT_VPN),
            networkValidated = capabilities?.hasCapability(
                NetworkCapabilities.NET_CAPABILITY_VALIDATED
            ) ?: false,
            vpnState = safeVpnState(vpnState),
            downloadedBytes = downloadedBytes.coerceAtLeast(0L),
            uploadedBytes = uploadedBytes.coerceAtLeast(0L),
            lastErrorCategory = lastErrorCategory
        )
    }

    private fun NetworkCapabilities?.hasTransport(transport: Int): Boolean =
        this?.hasTransport(transport) ?: false

    /** Visible to unit tests; production calls are serialized by [archiveLock]. */
    internal fun writeArchive(
        directory: File,
        metadata: SafeMetadata,
        entries: List<LogBuffer.Entry>,
        nowMillis: Long,
        runtimeProfile: RuntimeProfileSnapshot = RuntimeProfileSnapshot.empty(),
        journalBytes: ByteArray = ByteArray(0)
    ): File {
        require(nowMillis >= 0L) { "Invalid diagnostics timestamp" }
        ensurePrivateDirectory(directory)
        pruneArchives(directory, keep = null, maximumFiles = MAX_ARCHIVE_FILES - 1)

        val finalFile = nextArchiveFile(directory, nowMillis)
        val temporaryFile = File(directory, finalFile.name + TEMP_SUFFIX)
        if (temporaryFile.exists() && !temporaryFile.delete()) {
            throw IOException("Unable to prepare diagnostics archive")
        }

        try {
            FileOutputStream(temporaryFile, false).use { fileOutput ->
                LimitedOutputStream(fileOutput, MAX_ARCHIVE_BYTES).use { limitedOutput ->
                    ZipOutputStream(limitedOutput, StandardCharsets.UTF_8).use { zip ->
                        writeZipEntry(zip, "report.json", metadataJson(metadata))
                        writeZipEntry(zip, "runtime_profile.json") { output ->
                            streamRuntimeProfileJson(output, runtimeProfile)
                        }
                        writeZipEntry(zip, "logs.txt", renderLogs(entries, journalBytes, nowMillis))
                    }
                }
            }
            applyOwnerOnlyPermissions(temporaryFile)
            if (!temporaryFile.renameTo(finalFile)) {
                throw IOException("Unable to finalize diagnostics archive")
            }
            applyOwnerOnlyPermissions(finalFile)
            pruneArchives(directory, keep = finalFile, maximumFiles = MAX_ARCHIVE_FILES)
            return finalFile
        } catch (failure: Exception) {
            temporaryFile.delete()
            finalFile.delete()
            throw failure
        }
    }

    private fun ensurePrivateDirectory(directory: File) {
        if (!directory.exists() && !directory.mkdirs()) {
            throw IOException("Unable to create diagnostics directory")
        }
        if (!directory.isDirectory) {
            throw IOException("Invalid diagnostics directory")
        }
        applyOwnerOnlyPermissions(directory)
    }

    private fun applyOwnerOnlyPermissions(file: File) {
        file.setReadable(false, false)
        file.setWritable(false, false)
        file.setExecutable(false, false)
        file.setReadable(true, true)
        file.setWritable(true, true)
        if (file.isDirectory) file.setExecutable(true, true)
    }

    private fun nextArchiveFile(directory: File, nowMillis: Long): File {
        for (suffix in 0..99) {
            val discriminator = if (suffix == 0) "" else "-$suffix"
            val candidate = File(
                directory,
                "$ARCHIVE_PREFIX$nowMillis$discriminator$ARCHIVE_SUFFIX"
            )
            if (!candidate.exists() && !File(directory, candidate.name + TEMP_SUFFIX).exists()) {
                return candidate
            }
        }
        throw IOException("Unable to allocate diagnostics archive")
    }

    private fun pruneArchives(directory: File, keep: File?, maximumFiles: Int) {
        val temporaryFiles = directory.listFiles()
            .orEmpty()
            .filter { it.isFile && it.name.startsWith(ARCHIVE_PREFIX) && it.name.endsWith(TEMP_SUFFIX) }
        temporaryFiles.forEach(File::delete)
        if (temporaryFiles.any(File::exists)) {
            throw IOException("Unable to clean diagnostics cache")
        }

        val archives = directory.listFiles()
            .orEmpty()
            .filter {
                it.isFile &&
                    it.name.startsWith(ARCHIVE_PREFIX) &&
                    it.name.endsWith(ARCHIVE_SUFFIX) &&
                    it != keep
            }
            .sortedWith(compareByDescending<File> { it.lastModified() }.thenByDescending { it.name })

        val slotsForOtherFiles = (maximumFiles - if (keep == null) 0 else 1).coerceAtLeast(0)
        archives.drop(slotsForOtherFiles).forEach(File::delete)

        val remaining = directory.listFiles()
            .orEmpty()
            .count {
                it.isFile &&
                    it.name.startsWith(ARCHIVE_PREFIX) &&
                    it.name.endsWith(ARCHIVE_SUFFIX)
            }
        if (remaining > maximumFiles) {
            throw IOException("Unable to bound diagnostics cache")
        }
    }

    private fun writeZipEntry(zip: ZipOutputStream, name: String, bytes: ByteArray) {
        writeZipEntry(zip, name) { output -> output.write(bytes) }
    }

    private fun writeZipEntry(
        zip: ZipOutputStream,
        name: String,
        writeContent: (OutputStream) -> Unit
    ) {
        val entry = ZipEntry(name).apply { time = 0L }
        zip.putNextEntry(entry)
        writeContent(zip)
        zip.closeEntry()
    }

    private fun metadataJson(metadata: SafeMetadata): ByteArray {
        val json = buildJsonObject {
            put("schema_version", 1)
            put("created_at_epoch_ms", metadata.createdAtEpochMs.coerceAtLeast(0L))
            put("app", buildJsonObject {
                put("version_name", safeLabel(metadata.versionName, MAX_VERSION_LABEL_CHARS))
                put("version_code", metadata.versionCode.coerceAtLeast(0))
                put("debug_build", metadata.debugBuild)
            })
            put("device", buildJsonObject {
                put("manufacturer", safeLabel(metadata.manufacturer, MAX_DEVICE_LABEL_CHARS))
                put("model", safeLabel(metadata.model, MAX_DEVICE_LABEL_CHARS))
                put("sdk", metadata.sdk.coerceAtLeast(0))
                put("abi", safeLabel(metadata.abi, MAX_DEVICE_LABEL_CHARS))
            })
            put("runtime", buildJsonObject {
                put("process_uptime_ms", metadata.processUptimeMs.coerceAtLeast(0L))
                put("heap_used_bytes", metadata.heapUsedBytes.coerceAtLeast(0L))
                put("heap_max_bytes", metadata.heapMaxBytes.coerceAtLeast(0L))
                put("available_processors", metadata.availableProcessors.coerceAtLeast(1))
                put("power_save", metadata.powerSaveMode)
                put("device_idle", metadata.deviceIdleMode)
                put("interactive", metadata.interactive)
                metadata.thermalStatus?.takeIf { it in 0..6 }?.let {
                    put("thermal_status", it)
                }
                metadata.batteryPercent?.takeIf { it in 0..100 }?.let {
                    put("battery_percent", it)
                }
                metadata.batteryTemperatureDeciC?.takeIf { it in -500..1_500 }?.let {
                    put("battery_temperature_deci_c", it)
                }
                metadata.batteryCharging?.let { put("battery_charging", it) }
            })
            put("network", buildJsonObject {
                metadata.networkMetered?.let { put("metered", it) }
                put("wifi", metadata.hasWifi)
                put("cellular", metadata.hasCellular)
                put("ethernet", metadata.hasEthernet)
                put("vpn_transport", metadata.hasVpnTransport)
                put("validated", metadata.networkValidated)
            })
            put("vpn", buildJsonObject {
                put("state", safeVpnState(metadata.vpnState))
                put("downloaded_bytes", metadata.downloadedBytes.coerceAtLeast(0L))
                put("uploaded_bytes", metadata.uploadedBytes.coerceAtLeast(0L))
                metadata.lastErrorCategory?.let { put("last_error_category", it) }
            })
        }
        val bytes = json.toString().toByteArray(StandardCharsets.UTF_8)
        check(bytes.size <= 8 * 1024) { "Diagnostics metadata exceeded its bound" }
        return bytes
    }

    /** Fixed-schema aggregate profiler export; contains no free-form strings. */
    internal fun runtimeProfileJson(profile: RuntimeProfileSnapshot): ByteArray {
        val output = ByteArrayOutputStream()
        streamRuntimeProfileJson(output, profile)
        return output.toByteArray()
    }

    /**
     * Writes the large rolling profile directly into its ZIP entry. Only one
     * sample JsonObject/String/ByteArray exists at a time, instead of retaining
     * a 3,600-sample DOM and then duplicating it as a full String and byte array.
     */
    private fun streamRuntimeProfileJson(output: OutputStream, profile: RuntimeProfileSnapshot) {
        val samples = profile.samples.takeLast(3_600)
        val sink = BoundedUtf8Sink(output, MAX_RUNTIME_PROFILE_BYTES)
        sink.write("{\"schema_version\":1,\"enabled\":")
        sink.write(profile.enabled.toString())
        val windowMs = if (samples.size < 2) 0L else
            (samples.last().elapsedRealtimeMs - samples.first().elapsedRealtimeMs).coerceAtLeast(0)
        sink.write(",\"window_seconds\":${windowMs / 1000.0},\"sample_interval_ms\":null,\"adaptive_sampling\":true,\"native_activity_available\":false,\"sample_count\":")
        sink.write(samples.size.toString())
        sink.write(",\"totals\":")
        sink.write(countersJson(profile.counters).toString())
        sink.write(",\"samples\":[")
        samples.forEachIndexed { index, sample ->
            if (index > 0) sink.write(",")
            val previous = samples.getOrNull(index - 1)
            val previousCounters = previous?.counters ?: sample.counters
            val sampleJson = buildJsonObject {
                put("age_ms", (profile.capturedAtElapsedMs - sample.elapsedRealtimeMs).coerceAtLeast(0L))
                put("interval_ms", previous?.let {
                    (sample.elapsedRealtimeMs - it.elapsedRealtimeMs).coerceAtLeast(0L)
                } ?: 0L)
                put("process_cpu_ms", sample.processCpuTimeMs)
                put("process_cpu_delta_ms", previous?.let {
                    (sample.processCpuTimeMs - it.processCpuTimeMs).coerceAtLeast(0L)
                } ?: 0L)
                put("heap_used_bytes", sample.heapUsedBytes)
                put("native_heap_bytes", sample.nativeHeapBytes)
                put("threads", sample.threadCount)
                put("gc_count", sample.gcCount)
                put("gc_time_ms", sample.gcTimeMs)
                put("blocking_gc_count", sample.blockingGcCount)
                put("uid_rx_bytes", sample.uidRxBytes)
                put("uid_tx_bytes", sample.uidTxBytes)
                put("uid_rx_delta_bytes", previous?.let {
                    (sample.uidRxBytes - it.uidRxBytes).coerceAtLeast(0L)
                } ?: 0L)
                put("uid_tx_delta_bytes", previous?.let {
                    (sample.uidTxBytes - it.uidTxBytes).coerceAtLeast(0L)
                } ?: 0L)
                sample.batteryCurrentUa?.let { put("battery_current_ua", it) }
                sample.batteryChargeCounterUah?.let { put("battery_charge_counter_uah", it) }
                sample.batteryVoltageMv?.let { put("battery_voltage_mv", it) }
                sample.batteryPercent?.let { put("battery_percent", it) }
                sample.batteryTemperatureDeciC?.let { put("battery_temperature_deci_c", it) }
                sample.batteryCharging?.let { put("battery_charging", it) }
                put("power_save", sample.powerSave)
                put("device_idle", sample.deviceIdle)
                put("interactive", sample.interactive)
                sample.thermalStatus?.let { put("thermal_status", it) }
                put("wifi", sample.network.wifi)
                put("cellular", sample.network.cellular)
                put("ethernet", sample.network.ethernet)
                put("network_validated", sample.network.validated)
                sample.network.metered?.let { put("network_metered", it) }
                put("vpn_connected", sample.vpnConnected)
                put("vpn_uptime_ms", sample.vpnUptimeMs)
                put("activity", activityDeltaJson(sample.counters, previousCounters))
                put("gauges", gaugeJson(sample.counters))
            }
            sink.write(sampleJson.toString())
        }
        sink.write("]}")
    }

    private class BoundedUtf8Sink(
        private val output: OutputStream,
        private val maximumBytes: Int
    ) {
        private var writtenBytes = 0

        fun write(value: String) {
            val bytes = value.toByteArray(StandardCharsets.UTF_8)
            if (writtenBytes + bytes.size > maximumBytes) {
                throw IOException("Runtime profile exceeded its bound")
            }
            output.write(bytes)
            writtenBytes += bytes.size
        }
    }

    private fun countersJson(c: RuntimeCounters) = buildJsonObject {
        put("tun_packets_up", c.tunPacketsUp); put("tun_bytes_up", c.tunBytesUp)
        put("tun_packets_down", c.tunPacketsDown); put("tun_bytes_down", c.tunBytesDown)
        put("tcp_opened", c.tcpOpened); put("tcp_closed", c.tcpClosed)
        put("tcp_active", c.tcpActive); put("tcp_peak", c.tcpPeak)
        put("udp_opened", c.udpOpened); put("udp_closed", c.udpClosed)
        put("udp_active", c.udpActive); put("udp_peak", c.udpPeak)
        put("dns_queries", c.dnsQueries); put("dns_intercepted", c.dnsIntercepted)
        put("quic_blocked", c.quicBlocked)
        put("reality_attempts", c.realityAttempts); put("reality_successes", c.realitySuccesses)
        put("reality_failures", c.realityFailures); put("reality_retries", c.realityRetries)
        put("reality_cancellations", c.realityCancellations)
        put("reality_active", c.realityActive); put("reality_peak", c.realityPeak)
        put("mux_sessions_opened", c.muxSessionsOpened); put("mux_sessions_closed", c.muxSessionsClosed)
        put("mux_sessions_reused", c.muxSessionsReused)
        put("mux_session_active", c.muxSessionActive); put("mux_session_peak", c.muxSessionPeak)
        put("mux_physical_opened", c.muxPhysicalOpened); put("mux_physical_closed", c.muxPhysicalClosed)
        put("mux_physical_active", c.muxPhysicalActive); put("mux_physical_peak", c.muxPhysicalPeak)
        put("mux_failures", c.muxFailures)
        put("restart_network", c.restartNetwork); put("restart_routing", c.restartRouting)
        put("restart_settings", c.restartSettings); put("restart_applications", c.restartApplications)
        put("restart_certificates", c.restartCertificates); put("restart_configuration", c.restartConfiguration)
        put("network_available", c.networkAvailable); put("network_lost", c.networkLost)
        put("network_capabilities", c.networkCapabilities); put("network_link_properties", c.networkLinkProperties)
        put("network_meaningful_changes", c.networkMeaningfulChanges)
        put("network_callbacks_active", c.networkCallbacksActive); put("network_callbacks_peak", c.networkCallbacksPeak)
        put("reader_starts", c.readerStarts); put("reader_stops", c.readerStops)
        put("readers_active", c.readersActive); put("readers_peak", c.readersPeak)
        put("vpn_starts", c.vpnStarts); put("vpn_stops", c.vpnStops)
        put("tun_zero_read_backoffs", c.tunZeroReadBackoffs)
        put("tcp_selector_empty_yields", c.tcpSelectorEmptyYields)
        put("udp_selector_empty_yields", c.udpSelectorEmptyYields)
    }

    private fun activityDeltaJson(current: RuntimeCounters, previous: RuntimeCounters) = buildJsonObject {
        fun delta(value: Long, old: Long) = (value - old).coerceAtLeast(0L)
        put("tun_packets_up", delta(current.tunPacketsUp, previous.tunPacketsUp))
        put("tun_bytes_up", delta(current.tunBytesUp, previous.tunBytesUp))
        put("tun_packets_down", delta(current.tunPacketsDown, previous.tunPacketsDown))
        put("tun_bytes_down", delta(current.tunBytesDown, previous.tunBytesDown))
        put("tcp_opened", delta(current.tcpOpened, previous.tcpOpened))
        put("tcp_closed", delta(current.tcpClosed, previous.tcpClosed))
        put("udp_opened", delta(current.udpOpened, previous.udpOpened))
        put("udp_closed", delta(current.udpClosed, previous.udpClosed))
        put("dns_queries", delta(current.dnsQueries, previous.dnsQueries))
        put("dns_intercepted", delta(current.dnsIntercepted, previous.dnsIntercepted))
        put("quic_blocked", delta(current.quicBlocked, previous.quicBlocked))
        put("reality_attempts", delta(current.realityAttempts, previous.realityAttempts))
        put("reality_successes", delta(current.realitySuccesses, previous.realitySuccesses))
        put("reality_failures", delta(current.realityFailures, previous.realityFailures))
        put("reality_cancellations", delta(current.realityCancellations, previous.realityCancellations))
        put("reality_retries", delta(current.realityRetries, previous.realityRetries))
        put("mux_sessions_opened", delta(current.muxSessionsOpened, previous.muxSessionsOpened))
        put("mux_sessions_closed", delta(current.muxSessionsClosed, previous.muxSessionsClosed))
        put("mux_sessions_reused", delta(current.muxSessionsReused, previous.muxSessionsReused))
        put("mux_physical_opened", delta(current.muxPhysicalOpened, previous.muxPhysicalOpened))
        put("mux_physical_closed", delta(current.muxPhysicalClosed, previous.muxPhysicalClosed))
        put("mux_failures", delta(current.muxFailures, previous.muxFailures))
        put("restarts", delta(
            current.restartNetwork + current.restartRouting + current.restartSettings +
                current.restartApplications + current.restartCertificates + current.restartConfiguration,
            previous.restartNetwork + previous.restartRouting + previous.restartSettings +
                previous.restartApplications + previous.restartCertificates + previous.restartConfiguration
        ))
        put("network_callbacks", delta(
            current.networkAvailable + current.networkLost + current.networkCapabilities + current.networkLinkProperties,
            previous.networkAvailable + previous.networkLost + previous.networkCapabilities + previous.networkLinkProperties
        ))
        put("network_meaningful_changes", delta(current.networkMeaningfulChanges, previous.networkMeaningfulChanges))
        put("reader_starts", delta(current.readerStarts, previous.readerStarts))
        put("reader_stops", delta(current.readerStops, previous.readerStops))
        put("tun_zero_read_backoffs", delta(current.tunZeroReadBackoffs, previous.tunZeroReadBackoffs))
        put("tcp_selector_empty_yields", delta(current.tcpSelectorEmptyYields, previous.tcpSelectorEmptyYields))
        put("udp_selector_empty_yields", delta(current.udpSelectorEmptyYields, previous.udpSelectorEmptyYields))
    }

    private fun gaugeJson(c: RuntimeCounters) = buildJsonObject {
        put("tcp_active", c.tcpActive); put("tcp_peak", c.tcpPeak)
        put("udp_active", c.udpActive); put("udp_peak", c.udpPeak)
        put("reality_active", c.realityActive); put("reality_peak", c.realityPeak)
        put("mux_session_active", c.muxSessionActive); put("mux_session_peak", c.muxSessionPeak)
        put("mux_physical_active", c.muxPhysicalActive); put("mux_physical_peak", c.muxPhysicalPeak)
        put("readers_active", c.readersActive); put("readers_peak", c.readersPeak)
        put("network_callbacks_active", c.networkCallbacksActive)
        put("network_callbacks_peak", c.networkCallbacksPeak)
    }

    private data class LogLine(val timeMs: Long, val text: String)

    private fun renderLogs(entries: List<LogBuffer.Entry>, journalBytes: ByteArray, nowMillis: Long): ByteArray {
        val timestampFormat = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply {
            timeZone = TimeZone.getTimeZone("UTC")
        }
        val lines = entries.takeLast(MAX_LOG_ENTRIES).map { entry ->
            val ageMs = (nowMillis - entry.timestamp).coerceIn(0L, MAX_LOG_AGE_MS)
            LogLine(
                entry.timestamp,
                "${timestampFormat.format(Date(entry.timestamp))} level=${entry.level.name} source=app age_ms=$ageMs event=${redactMessage(entry.message)}\n"
            )
        } + safeJournalLines(journalBytes, timestampFormat)
        val newestLines = ArrayDeque<String>()
        var byteCount = 0
        for (item in lines.sortedByDescending(LogLine::timeMs).take(MAX_LOG_ENTRIES)) {
            val line = item.text
            val lineBytes = line.toByteArray(StandardCharsets.UTF_8).size
            if (lineBytes > MAX_LOG_BYTES) continue
            if (byteCount + lineBytes > MAX_LOG_BYTES) break
            newestLines.addFirst(line)
            byteCount += lineBytes
        }
        return buildString(byteCount) {
            newestLines.forEach(::append)
        }.toByteArray(StandardCharsets.UTF_8)
    }

    private fun safeJournalLines(bytes: ByteArray, timestampFormat: SimpleDateFormat): List<LogLine> {
        if (bytes.isEmpty()) return emptyList()
        return bytes.toString(StandardCharsets.UTF_8).lineSequence().mapNotNull { line ->
            runCatching {
                val event = Json.parseToJsonElement(line).jsonObject
                val timeMs = event.getValue("time_ms").jsonPrimitive.content.toLong()
                val process = DiagnosticProcess.valueOf(event.getValue("process").jsonPrimitive.content.uppercase(Locale.ROOT))
                val severity = DiagnosticSeverity.valueOf(event.getValue("severity").jsonPrimitive.content.uppercase(Locale.ROOT))
                val code = DiagnosticEventCode.valueOf(event.getValue("code").jsonPrimitive.content.uppercase(Locale.ROOT))
                val failure = DiagnosticFailure.valueOf(event.getValue("failure").jsonPrimitive.content.uppercase(Locale.ROOT))
                LogLine(
                    timeMs,
                    "${timestampFormat.format(Date(timeMs))} level=${severity.name} source=${process.name.lowercase(Locale.ROOT)} event=${code.name} failure=${failure.name}\n"
                )
            }.getOrNull()
        }.take(MAX_LOG_ENTRIES).toList()
    }

    /**
     * Converts arbitrary log text into a tiny allowlisted event summary.
     * No non-allowlisted word or value is ever copied to the archive.
     */
    internal fun redactMessage(message: String): String {
        var candidate = message
            .take(MAX_RAW_LOG_CHARS)
            .replace('\n', ' ')
            .replace('\r', ' ')
            .replace('\t', ' ')
        candidate = SENSITIVE_KEY_VALUE.replace(candidate, " ")
        candidate = URI.replace(candidate, " ")
        candidate = EMAIL.replace(candidate, " ")
        candidate = IPV4.replace(candidate, " ")
        candidate = IPV6.replace(candidate, " ")
        candidate = UUID.replace(candidate, " ")
        candidate = DOMAIN.replace(candidate, " ")

        // Capture only known exception class names before the generic long-token
        // scrubber removes constructs such as "error=SocketTimeoutException".
        val safeExceptions = LinkedHashSet<String>()
        EXCEPTION_CLASS.findAll(candidate).forEach { match ->
            if (safeExceptions.size < MAX_SAFE_EXCEPTIONS && match.value in SAFE_EXCEPTION_CLASSES) {
                safeExceptions += match.value
            }
        }
        candidate = LONG_SECRET.replace(candidate, " ")

        val safeTerms = LinkedHashSet<String>()
        WORD.findAll(candidate).forEach { match ->
            val normalized = match.value.lowercase(Locale.ROOT)
            if (normalized in SAFE_TERMS && safeTerms.size < MAX_SAFE_TERMS) {
                safeTerms += normalized
            }
        }

        val safeMetrics = LinkedHashSet<String>()
        SAFE_METRIC.findAll(candidate).forEach { match ->
            if (safeMetrics.size >= MAX_SAFE_METRICS) return@forEach
            val key = normalizeMetricKey(match.groupValues[1])
            val value = match.groupValues[2].lowercase(Locale.ROOT)
            safeMetrics += "$key=$value"
        }

        return buildList {
            addAll(safeTerms)
            addAll(safeMetrics)
            addAll(safeExceptions.map { "exception=$it" })
        }.takeIf(List<String>::isNotEmpty)?.joinToString(" ") ?: "redacted"
    }

    private fun normalizeMetricKey(value: String): String = when (value.lowercase(Locale.ROOT)) {
        "currentgeneration" -> "current_generation"
        "ipv6dns" -> "ipv6_dns"
        else -> value.lowercase(Locale.ROOT)
    }

    /**
     * Export only a fixed failure class, never the raw error string. This keeps
     * diagnostics useful even when verbose logging was enabled after a failed
     * connection, without leaking endpoints, profile names or credentials.
     */
    internal fun classifyVpnFailure(value: String?): String? {
        val text = value?.lowercase(Locale.ROOT)?.takeIf { it.isNotBlank() } ?: return null
        return when {
            "permission" in text || "prepared" in text || "revoked" in text -> "vpn_permission"
            "physical network" in text || "vpn network" in text || "network available" in text -> "underlying_network"
            "xray" in text || "libxray" in text || "socks listener" in text -> "xray_start"
            "packet tunnel" in text || "hev" in text -> "packet_frontend"
            "tun" in text || "vpn interface" in text || "establish" in text -> "tun_establish"
            "routing" in text || "selected applications" in text || "allow-list" in text -> "app_routing"
            "timeout" in text || "timed out" in text || "did not stop" in text -> "timeout"
            "dns" in text || "resolve" in text -> "dns"
            else -> "other"
        }
    }

    private fun safeVpnState(value: String): String = when (value.uppercase(Locale.ROOT)) {
        "DISCONNECTED" -> "disconnected"
        "CONNECTING" -> "connecting"
        "CONNECTED" -> "connected"
        "ERROR" -> "error"
        else -> "unknown"
    }

    /** Allows labels, not free-form text; dots and URI punctuation are discarded. */
    private fun safeLabel(value: String, maximumChars: Int): String {
        val sanitized = value
            .take(maximumChars * 2)
            .map { character ->
                if (character.isLetterOrDigit() || character == ' ' || character == '_' || character == '-') {
                    character
                } else {
                    '_'
                }
            }
            .joinToString("")
            .trim()
            .take(maximumChars)
        return sanitized.ifBlank { "unknown" }
    }

    internal data class SafeMetadata(
        val createdAtEpochMs: Long,
        val versionName: String,
        val versionCode: Int,
        val debugBuild: Boolean,
        val manufacturer: String,
        val model: String,
        val sdk: Int,
        val abi: String,
        val processUptimeMs: Long,
        val heapUsedBytes: Long,
        val heapMaxBytes: Long,
        val availableProcessors: Int,
        val powerSaveMode: Boolean,
        val deviceIdleMode: Boolean,
        val interactive: Boolean,
        val thermalStatus: Int?,
        val batteryPercent: Int?,
        val batteryTemperatureDeciC: Int?,
        val batteryCharging: Boolean?,
        val networkMetered: Boolean?,
        val hasWifi: Boolean,
        val hasCellular: Boolean,
        val hasEthernet: Boolean,
        val hasVpnTransport: Boolean,
        val networkValidated: Boolean,
        val vpnState: String,
        val downloadedBytes: Long,
        val uploadedBytes: Long,
        val lastErrorCategory: String? = null
    )

    private class LimitedOutputStream(
        output: OutputStream,
        private val maximumBytes: Long
    ) : FilterOutputStream(output) {
        private var written = 0L

        override fun write(value: Int) {
            claim(1)
            out.write(value)
        }

        override fun write(buffer: ByteArray, offset: Int, length: Int) {
            require(offset >= 0 && length >= 0 && offset <= buffer.size - length) {
                "Invalid diagnostics write range"
            }
            claim(length)
            out.write(buffer, offset, length)
        }

        private fun claim(byteCount: Int) {
            if (byteCount < 0 || written > maximumBytes - byteCount) {
                throw IOException("Diagnostics archive exceeded its size limit")
            }
            written += byteCount
        }
    }

    private val SENSITIVE_KEY_VALUE = Regex(
        pattern = """(?i)(?:[\"'])?\b(?:id|uuid|token|authorization|auth|cookie|password|passwd|secret|session|account(?:id)?|user(?:id)?|client(?:id)?|profile|config(?:uration)?|name|endpoint|server|address|host|hostname|domain|sni|url|uri|subscription|key|publickey|privatekey|shortid|email|network|fdhash|resolvedip|manufacturer|model)\b(?:[\"'])?(?:\s*[:=]\s*|\s+)(?:\"[^\"]*\"|'[^']*'|\[[^]]*]|[^\s,;]+)"""
    )
    private val URI = Regex("""(?i)\b[a-z][a-z0-9+.-]{1,31}://\S+""")
    private val EMAIL = Regex("""(?i)\b[a-z0-9.!#$%&'*+/=?^_`{|}~-]+@[a-z0-9.-]+\.[a-z]{2,63}\b""")
    private val IPV4 = Regex("""(?<!\d)(?:\d{1,3}\.){3}\d{1,3}(?!\d)""")
    private val IPV6 = Regex("""(?i)(?<![a-f0-9])(?:[a-f0-9]{1,4}:){2,7}[a-f0-9]{0,4}(?![a-f0-9])""")
    private val UUID = Regex("""(?i)\b[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\b""")
    private val DOMAIN = Regex("""(?i)\b(?:[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?\.)+[a-z]{2,63}\b""")
    private val LONG_SECRET = Regex("""(?i)(?<![a-z0-9_-])[a-z0-9_+/=-]{24,}(?![a-z0-9_-])""")
    private val WORD = Regex("""[A-Za-z][A-Za-z0-9_-]{1,31}""")
    private val EXCEPTION_CLASS = Regex("""\b[A-Za-z][A-Za-z0-9]{0,47}(?:Exception|Error)\b""")
    private val SAFE_METRIC = Regex(
        pattern = """(?i)\b(packets|length|pending|generation|currentgeneration|running|completed|force|mux|ipv6dns|ipv4|ipv6|failed|sleepseconds|reader|returned|allowed|disallowed|input|sdk|uptime|mode|state|transports|verify|compressed)\s*=\s*(true|false|-?\d{1,15}|global|rule|smart|wifi|cellular|ethernet|vpn|none|unknown|idle|preparing|connecting|connected|stopping|disconnected|error)\b"""
    )
    private val SAFE_TERMS = setOf(
        "abort", "available", "baseline", "buildtun", "cancel", "cancelled", "certificate",
        "close", "closed", "complete", "completed", "connect", "connected", "connecting",
        "connection", "decode", "disconnect", "disconnected", "dns", "error", "establish",
        "failed", "failure", "grpc", "handshake", "handlepathupdate", "http", "http2",
        "idle", "interrupt", "interrupted", "io", "lwip", "monitoring", "native", "network",
        "onavailable", "oncapabilitieschanged", "onstartcommand", "packet", "path", "preparing",
        "read", "reader", "ready", "reality", "receive", "received", "register", "registered",
        "restart", "retry", "route", "routing", "send", "sent", "service", "settings", "socket",
        "stack", "start", "started", "startvpn", "stop", "stopped", "stopping", "switch",
        "switchconfiguration", "switchvpn", "tcp", "timeout", "tls", "tun", "tun-reader", "udp",
        "unregister", "unregistered", "verify", "vless", "vpn", "websocket", "write", "xhttp"
    )
    private val SAFE_EXCEPTION_CLASSES = setOf(
        "CancellationException",
        "ConnectException",
        "EOFException",
        "IOException",
        "IllegalArgumentException",
        "IllegalStateException",
        "NoRouteToHostException",
        "ProtocolException",
        "SocketException",
        "SocketTimeoutException",
        "SSLException",
        "SSLHandshakeException",
        "UnknownHostException"
    )
}
