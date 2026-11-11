package pw.idrug.connections.connection

/** Distinct even for same-millisecond updates, clock rollback, and overflow. */
internal fun nextRoutingRevision(previous: Long, wallClockMillis: Long): Long =
    if (previous == Long.MAX_VALUE) Long.MIN_VALUE else maxOf(previous + 1, wallClockMillis)
