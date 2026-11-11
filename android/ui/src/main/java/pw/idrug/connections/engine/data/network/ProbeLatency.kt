package pw.idrug.connections.engine.data.network

/** HTTP-derived estimate, NOT ICMP RTT. Apply exactly once, at the UI boundary. */
internal object ProbeLatency {
    fun result(rawMilliseconds: Int): LatencyResult = if (rawMilliseconds > 0) {
        LatencyResult.Success((rawMilliseconds / 3.3).toInt().coerceAtLeast(1))
    } else LatencyResult.Failed
}
