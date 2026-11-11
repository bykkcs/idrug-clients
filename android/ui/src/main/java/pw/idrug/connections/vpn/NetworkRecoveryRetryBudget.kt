package pw.idrug.connections.vpn

/** Two event-scoped retries; never a periodic VPN watchdog. */
internal class NetworkRecoveryRetryBudget {
    private var identity: Triple<Long, Long, Long>? = null
    private var attempts = 0

    @Synchronized
    fun nextDelay(request: Long, networkHandle: Long, pathRevision: Long): Long? {
        val next = Triple(request, networkHandle, pathRevision)
        if (identity != next) {
            identity = next
            attempts = 0
        }
        return when (attempts++) {
            0 -> 500L
            1 -> 2_000L
            else -> null
        }
    }

    @Synchronized
    fun reset() {
        identity = null
        attempts = 0
    }
}
