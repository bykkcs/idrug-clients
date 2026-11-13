package pw.idrug.connections.engine.xray

/** Admission budget, not an eviction policy. Existing calls survive saturation. */
internal object HevResourcePolicy {
    const val TASK_STACK_BYTES = 86_016
    fun maxSessions(lowRam: Boolean): Int = if (lowRam) 256 else 1024
}
