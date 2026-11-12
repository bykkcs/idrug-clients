package pw.idrug.connections.vpn.logging

import android.content.Context
import android.os.Build
import android.os.SystemClock
import android.util.Log
import pw.idrug.connections.engine.util.LogBuffer
import pw.idrug.connections.BuildConfig
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

object IDrugDiagnostics {
    const val PREFERENCE_KEY = "diagnosticLoggingEnabled"

    private const val TAG = "iDrugDiag"
    private val formatter = SimpleDateFormat("HH:mm:ss.SSS", Locale.US)
    private val enabled = AtomicBoolean(false)
    private val bufferGate = Any()
    private val lastReleaseErrorNanos = AtomicLong(0L)
    private var appContext: Context? = null
    private var probeProcess = false
    private var previousCrashHandler: Thread.UncaughtExceptionHandler? = null
    private var crashHandler: Thread.UncaughtExceptionHandler? = null

    fun initialize(context: Context, enabledAtStartup: Boolean, isProbeProcess: Boolean) {
        synchronized(bufferGate) {
            appContext = context.applicationContext
            probeProcess = isProbeProcess
        }
        setEnabled(enabledAtStartup, atStartup = true)
    }

    /**
     * Enables or disables the process-local diagnostics ring.
     *
     * Every build starts disabled and must be explicitly enabled by the user.
     * Disabling is synchronized with writers and clears every buffered event.
     */
    fun setEnabled(value: Boolean, atStartup: Boolean = false) {
        synchronized(bufferGate) {
            val changed = enabled.getAndSet(value) != value
            IDrugRuntimeProfiler.setEnabled(value)
            val context = appContext
            if (context != null && (changed || (value && atStartup))) {
                DiagnosticJournal.setEnabled(context, value, probeProcess, atStartup)
                if (value) installCrashRecorder() else removeCrashRecorder()
            }
            if (!value) {
                LogBuffer.clear()
            } else if (changed) {
                LogBuffer.append("[$TAG] service monitoring started", IDrugLogger.Level.info)
            }
        }
    }

    fun isEnabled(): Boolean = enabled.get()

    internal fun emitToSinkIfEnabled(
        message: String,
        level: IDrugLogger.Level,
        sink: ((String, IDrugLogger.Level) -> Unit)?
    ) {
        if (!enabled.get() || sink == null) return
        synchronized(bufferGate) {
            if (enabled.get()) sink(message, level)
        }
    }

    fun mark(event: String) {
        if (!enabled.get()) return
        DiagnosticEventCode.fromMessage(event)?.let {
            DiagnosticJournal.record(it, DiagnosticSeverity.INFO)
        }
        write("D", event)
    }

    fun warn(event: String) {
        if (!enabled.get()) return
        DiagnosticJournal.record(
            DiagnosticEventCode.fromMessage(event) ?: DiagnosticEventCode.VPN_WARNING,
            DiagnosticSeverity.WARNING
        )
        write("W", event)
    }

    fun error(event: String, throwable: Throwable? = null) {
        if (!enabled.get()) {
            write("E", event)
            return
        }
        DiagnosticJournal.record(
            DiagnosticEventCode.fromMessage(event) ?: DiagnosticEventCode.VPN_FAILURE,
            DiagnosticSeverity.ERROR,
            throwable
        )
        val suffix = throwable?.let { " error=${it.javaClass.simpleName}:${it.message}" }.orEmpty()
        write("E", event + suffix)
    }

    private fun installCrashRecorder() {
        if (crashHandler != null) return
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        val handler = Thread.UncaughtExceptionHandler { thread, failure ->
            DiagnosticJournal.recordUncaught(failure)
            if (previous != null) previous.uncaughtException(thread, failure)
            else kotlin.system.exitProcess(10)
        }
        previousCrashHandler = previous
        crashHandler = handler
        Thread.setDefaultUncaughtExceptionHandler(handler)
    }

    private fun removeCrashRecorder() {
        val handler = crashHandler ?: return
        if (Thread.getDefaultUncaughtExceptionHandler() === handler) {
            Thread.setDefaultUncaughtExceptionHandler(previousCrashHandler)
        }
        crashHandler = null
        previousCrashHandler = null
    }

    fun deviceSnapshot(): String {
        return "device sdk=${Build.VERSION.SDK_INT} manufacturer=${Build.MANUFACTURER} model=${Build.MODEL} uptime=${SystemClock.elapsedRealtime()}"
    }

    private fun write(level: String, event: String) {
        val bufferLevel = when (level) {
            "E" -> IDrugLogger.Level.error
            "W" -> IDrugLogger.Level.warning
            else -> IDrugLogger.Level.info
        }

        val bufferedEvent = appendIfEnabled(event, bufferLevel)

        if (!BuildConfig.DEBUG) {
            if (level == "E" && claimReleaseErrorLog()) {
                Log.e(TAG, "VPN diagnostic failure")
            }
            return
        }
        if (bufferedEvent == null) return
        when (level) {
            "E" -> Log.e(TAG, bufferedEvent)
            "W" -> Log.w(TAG, bufferedEvent)
            else -> Log.d(TAG, bufferedEvent)
        }
    }

    private fun appendIfEnabled(event: String, level: IDrugLogger.Level): String? {
        if (!enabled.get()) return null
        synchronized(bufferGate) {
            if (!enabled.get()) return null
            val bufferedEvent = if (BuildConfig.DEBUG) {
                val timestamp = synchronized(formatter) { formatter.format(Date()) }
                "$timestamp $event"
            } else {
                event
            }
            LogBuffer.append("[$TAG] $bufferedEvent", level)
            return bufferedEvent
        }
    }

    private fun claimReleaseErrorLog(): Boolean {
        val now = System.nanoTime()
        while (true) {
            val previous = lastReleaseErrorNanos.get()
            if (previous != 0L && now - previous < RELEASE_ERROR_LOG_INTERVAL_NANOS) {
                return false
            }
            if (lastReleaseErrorNanos.compareAndSet(previous, now)) return true
        }
    }

    private const val RELEASE_ERROR_LOG_INTERVAL_NANOS = 30_000_000_000L
}
