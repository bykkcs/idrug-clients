package pw.idrug.connections.engine.util

import pw.idrug.connections.vpn.logging.IDrugLogger
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock

/**
 * Process-local, thread-safe diagnostics ring.
 *
 * The ring never persists its raw messages. Exporters must apply their own
 * redaction before writing an archive. Appends are allocation-bounded and do
 * not publish a full-list snapshot; a list is materialized only when a caller
 * explicitly requests an export with [fetchLogs].
 */
object LogBuffer {

    internal const val MINIMUM_RETENTION_SECONDS = 30L * 60L
    internal const val MAXIMUM_ENTRIES = 10_000
    internal const val MAXIMUM_MESSAGE_CHARS = 4 * 1_024

    private const val retentionSeconds = 3_600L
    private const val maximumEntries = 5_000

    data class Entry(
        val timestamp: Long,
        val level: IDrugLogger.Level,
        val message: String
    )

    private val lock = ReentrantLock()
    private val entries = ArrayDeque<Entry>(maximumEntries + 1)

    fun append(message: String, level: IDrugLogger.Level) {
        appendAt(message, level, System.currentTimeMillis())
    }

    internal fun appendAt(message: String, level: IDrugLogger.Level, nowMillis: Long) {
        lock.withLock {
            entries.addLast(
                Entry(
                    timestamp = nowMillis,
                    level = level,
                    message = message.take(MAXIMUM_MESSAGE_CHARS)
                )
            )
            compact(nowMillis)
        }
    }

    fun fetchLogs(): List<Entry> = fetchLogsAt(System.currentTimeMillis())

    internal fun fetchLogsAt(nowMillis: Long): List<Entry> = lock.withLock {
        compact(nowMillis)
        entries.toList()
    }

    fun clear() {
        lock.withLock { entries.clear() }
    }

    /** Caller must hold [lock]. */
    private fun compact(nowMillis: Long) {
        val cutoff = nowMillis - retentionSeconds * 1_000L
        while (entries.isNotEmpty() && entries.first().timestamp < cutoff) {
            entries.removeFirst()
        }
        while (entries.size > maximumEntries) {
            entries.removeFirst()
        }
    }
}
