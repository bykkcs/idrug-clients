package pw.idrug.connections.engine.xray

/** Native callbacks carry an immutable run ID, including expected stop completions. */
class NativeWorkerEvents {
    private var next = 0L
    private var active = 0L
    private var callback: ((Int) -> Unit)? = null

    @Synchronized fun register(onExit: (Int) -> Unit): Long {
        check(active == 0L) { "A native worker still owns the packet path" }
        active = ++next
        callback = onExit
        return active
    }

    @Synchronized fun cancel(token: Long) {
        if (active == token) { active = 0; callback = null }
    }

    fun exited(token: Long, result: Int) {
        val notify = synchronized(this) {
            if (active != token) return
            active = 0
            callback.also { callback = null }
        }
        notify?.invoke(result)
    }
}
