package pw.idrug.connections.connection

import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

// Cold start, periodic work and account sync can all check the same rules in
// one burst. Keep this window well below the shortest user interval (1 h).
internal const val SMART_BACKGROUND_MIN_INTERVAL_MS = 5 * 60_000L

internal fun canReuseSmartRouting(
    currentFile: Boolean,
    lastCheck: Long,
    now: Long,
    minInterval: Long
): Boolean = currentFile && lastCheck in 1..now && now - lastCheck < minInterval

/** Entry refresh and WorkManager share the same lock as explicit imports. */
internal class ExternalSubscriptionRefresh(
    private val access: Mutex,
    private val metadata: (String) -> SubscriptionMetadata?,
    private val automaticHours: () -> Int?
) {
    fun due(names: List<String>, now: Long): List<String> {
        val hours = automaticHours() ?: return emptyList()
        return names.filter { metadata(it)?.isDue(now, hours) == true }
    }

    suspend fun refresh(
        name: String,
        automatic: Boolean,
        update: suspend (SubscriptionMetadata) -> Unit
    ): Boolean = access.withLock {
        // The list of candidates may predate a completed download, a 304,
        // deletion or a settings change. Only the current record can authorize IO.
        val current = metadata(name)
        if (automatic) {
            val hours = automaticHours() ?: return@withLock false
            if (current?.isDue(System.currentTimeMillis(), hours) != true) return@withLock false
        }
        checkNotNull(current) { "Подписка не найдена" }
        require(current.source == ProfileSource.EXTERNAL_SUBSCRIPTION) {
            "Можно обновить только стороннюю подписку"
        }
        update(current)
        true
    }

    private fun SubscriptionMetadata.isDue(now: Long, hours: Int): Boolean =
        source == ProfileSource.EXTERNAL_SUBSCRIPTION &&
            SubscriptionRefreshPolicy.isDue(now, updatedAt, updateIntervalHours, hours)
}
