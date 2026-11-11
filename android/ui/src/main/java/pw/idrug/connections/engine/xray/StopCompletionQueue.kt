package pw.idrug.connections.engine.xray

/** Decides callback ownership atomically, including callers racing completion. */
internal class StopCompletionQueue {
    enum class Registration { START_STOP, QUEUED, ALREADY_STOPPED }
    private var stopping = false
    private var stopped = false
    private val callbacks = mutableListOf<Runnable>()

    @Synchronized
    fun isStopping(): Boolean = stopping

    @Synchronized
    fun register(callback: Runnable): Registration {
        if (stopped) return Registration.ALREADY_STOPPED
        callbacks += callback
        if (stopping) return Registration.QUEUED
        stopping = true
        return Registration.START_STOP
    }

    @Synchronized
    fun complete(): List<Runnable> {
        stopped = true
        return callbacks.toList().also { callbacks.clear() }
    }
}
