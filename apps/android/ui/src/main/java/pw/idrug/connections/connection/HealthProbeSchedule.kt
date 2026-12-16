package pw.idrug.connections.connection

/** Owned by the monitor coroutine. Every deadline and byte counter belongs to one path. */
internal class HealthProbeSchedule {
    private var generation: Long? = null
    private var healthyChecks = 0
    private var failedChecks = 0
    private var rx = -1L
    private var due = 0L

    fun observe(now: Long, path: Long?, ownerChanged: Boolean): Boolean {
        if (!ownerChanged && generation == path) return false
        generation = path
        reset(now)
        return true
    }

    fun reset(now: Long) {
        healthyChecks = 0
        failedChecks = 0
        rx = -1L
        due = now + 12_000L
    }

    fun delayMillis(now: Long, manual: Boolean): Long =
        if (manual) 0L else (due - now).coerceAtLeast(0L)

    /** Read counters only when a positive delta can actually replace a probe. */
    inline fun canSkip(now: Long, manual: Boolean, healthy: Boolean, received: () -> Long): Boolean {
        if (manual || !healthy || rx < 0L) return false
        val current = received()
        if (current < rx || current - rx < 4_096L) return false
        record(now, true, current)
        return true
    }

    fun record(now: Long, healthy: Boolean?, received: Long = -1L) {
        rx = if (healthy == true) received else -1L
        failedChecks = if (healthy == false) (failedChecks + 1).coerceAtMost(2) else 0
        healthyChecks = if (healthy == true) (healthyChecks + 1).coerceAtMost(3) else 0
        due = now + if (healthy == null) 60_000L else healthProbeDelay(
            healthy, failedChecks, 3_000L, failoverProbeInterval(true, healthyChecks)
        )
    }
}
