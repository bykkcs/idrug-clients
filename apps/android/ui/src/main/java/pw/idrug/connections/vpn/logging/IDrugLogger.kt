package pw.idrug.connections.vpn.logging

import android.util.Log
import pw.idrug.connections.BuildConfig
import java.util.concurrent.atomic.AtomicLong

/**
 * Unified logger for iDrug Connections.
 *
 * `info`, `warning`, and `error` write to LogCat and optionally to a log
 * sink (user-facing log viewer wired by the VPN service).
 * `debug` writes to LogCat only in debug builds. Release builds keep debug
 * logging disabled and rate-limit public errors.
 */
class IDrugLogger(private val category: String) {
    private val lastReleaseErrorNanos = AtomicLong(0L)

    enum class Level { info, warning, error }

    fun info(message: String) {
        if (BuildConfig.DEBUG) {
            Log.i(category, message)
        }
        emitToSink(message, Level.info)
    }

    fun warning(message: String) {
        if (IDrugDiagnostics.isEnabled()) {
            DiagnosticJournal.record(DiagnosticEventCode.LOGGER_WARNING, DiagnosticSeverity.WARNING)
        }
        if (BuildConfig.DEBUG) {
            Log.w(category, message)
        }
        emitToSink(message, Level.warning)
    }

    fun error(message: String) {
        if (IDrugDiagnostics.isEnabled()) {
            DiagnosticJournal.record(DiagnosticEventCode.LOGGER_ERROR, DiagnosticSeverity.ERROR)
        }
        if (BuildConfig.DEBUG) {
            Log.e(category, message)
        } else if (claimReleaseErrorLog()) {
            Log.e(category, "VPN operation failed")
        }
        emitToSink(message, Level.error)
    }

    fun debug(message: String) {
        if (BuildConfig.DEBUG) {
            Log.d(category, message)
        }
    }

    private fun emitToSink(message: String, level: Level) {
        IDrugDiagnostics.emitToSinkIfEnabled(message, level, logSink)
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

    companion object {
        private const val RELEASE_ERROR_LOG_INTERVAL_NANOS = 30_000_000_000L
        @Volatile
        var logSink: ((String, Level) -> Unit)? = null
    }
}
