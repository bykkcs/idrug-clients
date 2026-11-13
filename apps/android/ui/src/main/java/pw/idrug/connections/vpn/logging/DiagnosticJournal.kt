package pw.idrug.connections.vpn.logging

import android.app.ActivityManager
import android.app.ApplicationExitInfo
import android.content.Context
import android.os.Build
import android.os.SystemClock
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.net.ConnectException
import java.net.SocketException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import javax.net.ssl.SSLException

/** Fixed vocabulary: no URL, profile name, endpoint, token or exception message enters this journal. */
internal enum class DiagnosticEventCode {
    PROCESS_START, PROCESS_UNCAUGHT, PROCESS_EXIT_CRASH, PROCESS_EXIT_NATIVE_CRASH,
    PROCESS_EXIT_ANR, PROCESS_EXIT_LOW_MEMORY, PROCESS_EXIT_OTHER,
    APP_STARTUP_DNS, APP_STARTUP_PREFERENCES, APP_STARTUP_COMPONENTS, APP_STARTUP_READY,
    VPN_START, VPN_READY, VPN_STOP, VPN_SWITCH, VPN_FAILURE, VPN_WARNING,
    TUN_ESTABLISHED, TUN_FAILURE, HEV_READY, HEV_FAILURE,
    XRAY_READY, XRAY_START_FAILURE, XRAY_RECONFIGURE_FAILURE, XRAY_STOP_FAILURE,
    NETWORK_AVAILABLE, NETWORK_LOST, NETWORK_MONITOR_FAILURE,
    NETWORK_RECOVERY_START, NETWORK_RECOVERY_COMPLETE, NETWORK_RECOVERY_FAILURE,
    TUNNEL_HEALTH_SUCCESS, TUNNEL_HEALTH_FAILURE,
    NETWORK_CONNECT_FAILURE, NETWORK_CALL_FAILURE, HTTP_CLIENT_ERROR, HTTP_SERVER_ERROR,
    DNS_FAILURE, SUBSCRIPTION_FAILURE, PROBE_FAILURE, ROUTING_FAILURE,
    LOGGER_WARNING, LOGGER_ERROR, DIAGNOSTIC_DROPPED;

    companion object {
        fun fromMessage(message: String): DiagnosticEventCode? {
            val value = message.lowercase()
            return when {
                value.startsWith("engine network recovery begin") -> NETWORK_RECOVERY_START
                value.startsWith("engine network recovery complete") -> NETWORK_RECOVERY_COMPLETE
                value.startsWith("engine network recovery failed") -> NETWORK_RECOVERY_FAILURE
                value == "active tunnel health success" -> TUNNEL_HEALTH_SUCCESS
                value == "active tunnel health failure" -> TUNNEL_HEALTH_FAILURE
                value.startsWith("startvpn") && "fail" in value -> VPN_FAILURE
                value.startsWith("startvpn") && "ready" in value -> VPN_READY
                value.startsWith("startvpn") -> VPN_START
                value.startsWith("stopvpn") || value.startsWith("finishstopvpn") -> VPN_STOP
                value.startsWith("switchvpn") -> VPN_SWITCH
                value.startsWith("buildtun") && ("fail" in value || "exception" in value) -> TUN_FAILURE
                value.startsWith("buildtun") && "establish" in value -> TUN_ESTABLISHED
                value.startsWith("hev") && ("fail" in value || "error" in value) -> HEV_FAILURE
                value.startsWith("hev") && "ready" in value -> HEV_READY
                value.startsWith("xray core") && "start failed" in value -> XRAY_START_FAILURE
                value.startsWith("xray core") && "reconfigure failed" in value -> XRAY_RECONFIGURE_FAILURE
                value.startsWith("xray core") && "stop failed" in value -> XRAY_STOP_FAILURE
                value.startsWith("xray core") && "ready" in value -> XRAY_READY
                "network onlost" in value -> NETWORK_LOST
                "network onavailable" in value -> NETWORK_AVAILABLE
                "network monitoring" in value && "fail" in value -> NETWORK_MONITOR_FAILURE
                "dns" in value && ("fail" in value || "error" in value) &&
                    "failed=false" !in value -> DNS_FAILURE
                "subscription" in value && ("fail" in value || "error" in value) -> SUBSCRIPTION_FAILURE
                "probe" in value && ("fail" in value || "error" in value) -> PROBE_FAILURE
                "routing" in value && ("fail" in value || "error" in value) -> ROUTING_FAILURE
                else -> null
            }
        }
    }
}

internal enum class DiagnosticSeverity { INFO, WARNING, ERROR, FATAL }
internal enum class DiagnosticProcess { MAIN, PROBE }
internal enum class DiagnosticFailure {
    NONE, DNS, TIMEOUT, TLS, CONNECT, SOCKET, IO, SECURITY, STATE, OOM, LINKAGE, OTHER;

    companion object {
        fun from(throwable: Throwable?): DiagnosticFailure = when (throwable) {
            null -> NONE
            is UnknownHostException -> DNS
            is SocketTimeoutException -> TIMEOUT
            is SSLException -> TLS
            is ConnectException -> CONNECT
            is SocketException -> SOCKET
            is IOException -> IO
            is SecurityException -> SECURITY
            is IllegalStateException -> STATE
            is OutOfMemoryError -> OOM
            is LinkageError -> LINKAGE
            else -> OTHER
        }
    }
}

internal data class SafeDiagnosticEvent(
    val timeMs: Long,
    val elapsedMs: Long,
    val process: DiagnosticProcess,
    val severity: DiagnosticSeverity,
    val code: DiagnosticEventCode,
    val failure: DiagnosticFailure = DiagnosticFailure.NONE
) {
    fun jsonLine(): String =
        "{\"time_ms\":$timeMs,\"elapsed_ms\":$elapsedMs,\"process\":\"${process.name.lowercase()}\"," +
            "\"severity\":\"${severity.name.lowercase()}\",\"code\":\"${code.name.lowercase()}\"," +
            "\"failure\":\"${failure.name.lowercase()}\"}\n"
}

/** Two owner-only, bounded files per process. Rotation is local and never touches user files. */
internal class DiagnosticJournalStorage(private val directory: File, process: DiagnosticProcess) {
    private val lock = Any()
    private val current = File(directory, "events-${process.name.lowercase()}.jsonl")
    private val previous = File(directory, "events-${process.name.lowercase()}-previous.jsonl")
    private var permissionsPrepared = false

    fun append(event: SafeDiagnosticEvent, sync: Boolean = false) = synchronized(lock) {
        if (!directory.exists() && !directory.mkdirs()) throw IOException("Diagnostics directory unavailable")
        if (!permissionsPrepared) {
            ownerOnly(directory)
            if (current.exists()) ownerOnly(current)
            if (previous.exists()) ownerOnly(previous)
            permissionsPrepared = true
        }
        val bytes = event.jsonLine().toByteArray(Charsets.UTF_8)
        if (current.length() + bytes.size > MAX_FILE_BYTES) {
            if (previous.exists() && !previous.delete()) throw IOException("Unable to rotate diagnostics")
            if (current.exists() && !current.renameTo(previous)) throw IOException("Unable to rotate diagnostics")
        }
        if (!current.exists()) {
            check(current.createNewFile()) { "Unable to create diagnostic journal" }
            ownerOnly(current)
        }
        FileOutputStream(current, true).use { output ->
            output.write(bytes)
            if (sync) output.fd.sync()
        }
    }

    fun snapshot(): ByteArray = synchronized(lock) {
        val first = previous.takeIf(File::isFile)?.readBytes() ?: ByteArray(0)
        val second = current.takeIf(File::isFile)?.readBytes() ?: ByteArray(0)
        first + second
    }

    fun clear() = synchronized(lock) {
        current.delete()
        previous.delete()
    }

    private fun ownerOnly(file: File) {
        file.setReadable(false, false)
        file.setWritable(false, false)
        file.setExecutable(false, false)
        file.setReadable(true, true)
        file.setWritable(true, true)
        if (file.isDirectory) file.setExecutable(true, true)
    }

    companion object { const val MAX_FILE_BYTES = 512 * 1024L }
}

/** Best-effort, explicitly opt-in flight recorder. No writer exists while diagnostics are off. */
internal object DiagnosticJournal {
    private val gate = Any()
    @Volatile private var storage: DiagnosticJournalStorage? = null
    @Volatile private var writer: ThreadPoolExecutor? = null
    @Volatile private var process = DiagnosticProcess.MAIN
    private val dropped = AtomicLong(0L)

    fun setEnabled(context: Context, enabled: Boolean, probeProcess: Boolean, atStartup: Boolean = false) {
        synchronized(gate) {
            if (enabled) {
                if (storage != null) return
                process = if (probeProcess) DiagnosticProcess.PROBE else DiagnosticProcess.MAIN
                dropped.set(0L)
                writer = ThreadPoolExecutor(
                    1, 1, 0L, TimeUnit.MILLISECONDS, ArrayBlockingQueue(512),
                    { task -> Thread(task, "idrug-diagnostic-journal").apply { isDaemon = true } },
                    { _, _ -> dropped.incrementAndGet() }
                )
                storage = DiagnosticJournalStorage(File(context.noBackupFilesDir, "diagnostics"), process)
                record(DiagnosticEventCode.PROCESS_START, DiagnosticSeverity.INFO)
                if (atStartup && !probeProcess) recordPreviousExits(context)
            } else {
                storage = null
                writer?.shutdownNow()
                writer = null
                dropped.set(0L)
                val directory = File(context.noBackupFilesDir, "diagnostics")
                for (kind in DiagnosticProcess.entries) {
                    DiagnosticJournalStorage(directory, kind).clear()
                }
                File(directory, "last-exit-ms").delete()
            }
        }
    }

    fun record(code: DiagnosticEventCode, severity: DiagnosticSeverity, failure: Throwable? = null) {
        val target = storage ?: return
        val executor = writer ?: return
        val event = SafeDiagnosticEvent(
            System.currentTimeMillis(), SystemClock.elapsedRealtime(), process,
            severity, code, DiagnosticFailure.from(failure)
        )
        try {
            executor.execute {
                synchronized(gate) {
                    if (storage === target) runCatching { target.append(event) }.onFailure { dropped.incrementAndGet() }
                }
            }
        } catch (_: RejectedExecutionException) {
            dropped.incrementAndGet()
        }
    }

    fun recordUncaught(failure: Throwable) {
        val target = storage ?: return
        val event = SafeDiagnosticEvent(
            System.currentTimeMillis(), SystemClock.elapsedRealtime(), process,
            DiagnosticSeverity.FATAL, DiagnosticEventCode.PROCESS_UNCAUGHT,
            DiagnosticFailure.from(failure)
        )
        synchronized(gate) {
            if (storage === target) runCatching { target.append(event, sync = true) }
        }
    }

    /** Export includes the previous process and current process, never arbitrary log text. */
    fun exportBytes(context: Context): ByteArray {
        if (storage == null) return ByteArray(0)
        runCatching { writer?.submit {}?.get(2, TimeUnit.SECONDS) }
        if (storage == null) return ByteArray(0)
        val directory = File(context.noBackupFilesDir, "diagnostics")
        val data = buildList {
            add(DiagnosticJournalStorage(directory, DiagnosticProcess.MAIN).snapshot())
            add(DiagnosticJournalStorage(directory, DiagnosticProcess.PROBE).snapshot())
        }.fold(ByteArray(0)) { result, bytes -> result + bytes }
        val lost = dropped.get()
        if (lost == 0L) return data
        val marker = SafeDiagnosticEvent(
            System.currentTimeMillis(), SystemClock.elapsedRealtime(), process,
            DiagnosticSeverity.WARNING, DiagnosticEventCode.DIAGNOSTIC_DROPPED
        ).jsonLine().toByteArray(Charsets.UTF_8)
        return data + marker
    }

    private fun recordPreviousExits(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        runCatching {
            val manager = context.getSystemService(ActivityManager::class.java) ?: return@runCatching
            val marker = File(context.noBackupFilesDir, "diagnostics/last-exit-ms")
            val last = marker.takeIf(File::isFile)?.readText()?.toLongOrNull() ?: 0L
            val exits = manager.getHistoricalProcessExitReasons(context.packageName, 0, 16)
                .filter { it.timestamp > last }
                .sortedBy { it.timestamp }
            exits.forEach { info ->
                val code = when (info.reason) {
                    ApplicationExitInfo.REASON_CRASH -> DiagnosticEventCode.PROCESS_EXIT_CRASH
                    ApplicationExitInfo.REASON_CRASH_NATIVE -> DiagnosticEventCode.PROCESS_EXIT_NATIVE_CRASH
                    ApplicationExitInfo.REASON_ANR -> DiagnosticEventCode.PROCESS_EXIT_ANR
                    ApplicationExitInfo.REASON_LOW_MEMORY -> DiagnosticEventCode.PROCESS_EXIT_LOW_MEMORY
                    else -> DiagnosticEventCode.PROCESS_EXIT_OTHER
                }
                record(code, DiagnosticSeverity.WARNING)
            }
            exits.lastOrNull()?.timestamp?.let { newest ->
                marker.parentFile?.mkdirs()
                marker.writeText(newest.toString())
                marker.setReadable(false, false)
                marker.setWritable(false, false)
                marker.setReadable(true, true)
                marker.setWritable(true, true)
            }
        }
    }
}
