package pw.idrug.connections.connection

/** Monotonic-time circuit breaker. An incident survives automatic configuration changes. */
internal class AutoFailoverPolicy {
    private val attempted = linkedSetOf<String>()
    private var failures = 0
    private var failureSince: Long? = null
    private var healthySince: Long? = null
    private var retryAt = 0L
    private var observedNetwork: Pair<Long, Long>? = null
    private var pathInterrupted = false

    fun reset() {
        attempted.clear()
        inconclusive()
        retryAt = 0
        observedNetwork = null
        pathInterrupted = false
    }

    /** Returns true when a previously observed physical path changed. */
    fun observeNetwork(network: Pair<Long, Long>?): Boolean {
        val changed = observedNetwork != null && observedNetwork != network
        if (network == null || changed) inconclusive()
        if (network == null) {
            pathInterrupted = true
        } else if ((changed && observedNetwork?.first != network.first) || pathInterrupted) {
            // An old path's failed reserve round must not impose its cooldown
            // on a newly usable path. Fresh traffic failures are still required.
            attempted.clear()
            retryAt = 0L
            pathInterrupted = false
        }
        observedNetwork = network
        return changed
    }

    /** A missing/changing physical path is not another failure of the active profile. */
    fun inconclusive() {
        failures = 0
        failureSince = null
        healthySince = null
    }

    /** No reserve was verified; keep the incident history and avoid a hot probe loop. */
    fun deferUnverified(now: Long) {
        inconclusive()
        retryAt = maxOf(retryAt, now + RETRY_MILLIS)
    }

    fun sample(healthy: Boolean, now: Long, minimumFailureMillis: Long = 0L): Boolean {
        if (healthy) {
            failures = 0
            failureSince = null
            val since = healthySince ?: now.also { healthySince = it }
            if (now - since >= STABLE_MILLIS) attempted.clear()
            return false
        }
        healthySince = null
        val since = failureSince ?: now.also { failureSince = it }
        failures++
        return failures >= 2 && now >= retryAt && now - since >= minimumFailureMillis
    }

    fun next(active: String?, candidates: List<String>, now: Long): String? {
        if (now < retryAt) return null
        active?.let(attempted::add)
        return candidates.firstOrNull { it !in attempted }?.also(attempted::add)
    }

    fun exhausted(now: Long) {
        retryAt = now + RETRY_MILLIS
        failures = 0
        failureSince = null
    }

    fun beginRetry(now: Long) {
        if (retryAt != 0L && now >= retryAt) {
            attempted.clear()
            retryAt = 0
        }
    }

    fun waitMillis(now: Long, normal: Long): Long = maxOf(normal, retryAt - now)

    companion object {
        const val STABLE_MILLIS = 120_000L
        const val RETRY_MILLIS = 120_000L
    }
}
