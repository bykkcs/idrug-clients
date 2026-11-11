package pw.idrug.connections.engine.data.network

/** Availability is known on first success; latency can only improve as other members finish. */
internal class ProbeResultAccumulator(private var remaining: Int) {
    private var best: Int? = null
    init { require(remaining > 0) }

    @Synchronized fun accept(milliseconds: Int): Int? {
        check(remaining > 0)
        remaining--
        if (milliseconds > 0 && (best == null || milliseconds < best!!)) {
            best = milliseconds
            return milliseconds
        }
        return if (remaining == 0 && best == null) -1 else null
    }
}
