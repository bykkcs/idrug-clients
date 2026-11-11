package pw.idrug.connections.account

/** A success checkpoint is never advanced by a failed or cancelled subscription download. */
internal class AccountSyncCheckpoint {
    private var successfulUrl: String? = null
    private var deniedUrl: String? = null
    private var retryAfterMs = 0L

    fun shouldSync(url: String, nowMs: Long): Boolean =
        successfulUrl != url && deniedUrl != url && nowMs >= retryAfterMs

    fun succeeded(url: String) {
        successfulUrl = url
        deniedUrl = null
        retryAfterMs = 0L
    }

    fun failed(url: String, nowMs: Long, retryable: Boolean) {
        if (!retryable) deniedUrl = url
        retryAfterMs = nowMs + 30_000L
    }

    fun reset() {
        successfulUrl = null
        deniedUrl = null
        retryAfterMs = 0L
    }
}
