package pw.idrug.connections.vpn

import java.util.concurrent.atomic.AtomicLong

/** State publication and command acceptance share the same lock and generation. */
internal class LifecycleRequestOwner(private val lock: Any) {
    private val revision = AtomicLong()

    fun get(): Long = revision.get()

    fun incrementAndGet(): Long = synchronized(lock) { revision.incrementAndGet() }

    fun publishIfCurrent(request: Long, publication: () -> Unit): Boolean = synchronized(lock) {
        if (revision.get() != request) return@synchronized false
        publication()
        true
    }
}
