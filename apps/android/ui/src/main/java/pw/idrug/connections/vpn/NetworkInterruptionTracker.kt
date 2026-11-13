package pw.idrug.connections.vpn

/**
 * Remember a selected path's suspension until its tunnel generation is replaced.
 * Callback edges must survive debounce: suspended -> available may occur before
 * the lifecycle worker reads the latest capabilities. No polling is needed.
 */
internal class NetworkInterruptionTracker<N : Any> {
    private val interrupted = mutableMapOf<N, Long>()
    private var nextRevision = 0L
    private val validationLost = mutableSetOf<N>()

    @Synchronized
    fun observeValidation(network: N, selected: N?, previous: Boolean?, validated: Boolean) {
        if (network != selected) return
        if (previous == true && !validated) validationLost.add(network)
        if (validated && validationLost.remove(network)) mark(network)
    }

    @Synchronized fun forget(network: N) {
        interrupted.remove(network)
        validationLost.remove(network)
    }

    @Synchronized
    fun observe(network: N, selected: N?, notSuspended: Boolean) {
        if (network == selected && !notSuspended) mark(network)
    }

    @Synchronized fun mark(network: N) { interrupted[network] = ++nextRevision }
    @Synchronized fun revision(network: N): Long = interrupted[network] ?: 0L
    @Synchronized fun acknowledge(network: N, revision: Long) {
        // A callback delivered during recovery belongs to the next recovery.
        if (interrupted[network] == revision) interrupted.remove(network)
    }

    @Synchronized
    fun needsRecovery(network: N, notSuspended: Boolean): Boolean =
        notSuspended && network in interrupted

    @Synchronized
    fun clear() {
        interrupted.clear()
        validationLost.clear()
    }
}
