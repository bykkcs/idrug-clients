package pw.idrug.connections.play

/** Transport/Play availability is distinct from an authoritative policy denial. */
enum class PaymentVisibility { VISIBLE, DENIED, UNAVAILABLE }

internal class PaymentVisibilityRefreshPolicy {
    private var nextRefreshAtMs = 0L
    fun shouldRefresh(nowMs: Long): Boolean = nowMs >= nextRefreshAtMs
    fun completed(result: PaymentVisibility, nowMs: Long) {
        nextRefreshAtMs = nowMs + if (result == PaymentVisibility.UNAVAILABLE) 30_000L else 300_000L
    }
    fun reset() { nextRefreshAtMs = 0L }
}
