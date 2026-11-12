package pw.idrug.connections.vpn

/**
 * Android may create a replacement Service while the old instance's asynchronous
 * native cleanup is still running. Process-wide socket/DNS/native resources
 * need one owner across those instances, not only a per-service request token.
 * Waiting never blocks Android's main thread or consumes a retry timer.
 */
internal class ProcessVpnOwnership {
    private var owner: Any? = null
    private val waiters = java.util.IdentityHashMap<Any, () -> Unit>()

    @Synchronized
    fun acquire(candidate: Any, whenAvailable: () -> Unit): Boolean {
        if (owner == null || owner === candidate) {
            owner = candidate
            waiters.remove(candidate)
            return true
        }
        // A newer START replaces the same service's obsolete continuation.
        waiters[candidate] = whenAvailable
        return false
    }

    @Synchronized fun owns(candidate: Any): Boolean = owner === candidate
    @Synchronized fun cancelWait(candidate: Any) { waiters.remove(candidate) }

    fun release(candidate: Any) {
        val ready = synchronized(this) {
            if (owner !== candidate) return
            owner = null
            waiters.values.toList().also { waiters.clear() }
        }
        // Reentrant acquisition is safe; a waiter still validates its service
        // and command generation before trying to acquire ownership again.
        ready.forEach { it() }
    }
}
