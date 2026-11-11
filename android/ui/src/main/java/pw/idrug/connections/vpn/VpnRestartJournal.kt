package pw.idrug.connections.vpn

import kotlinx.serialization.Serializable

/** Only an opaque profile ID is persisted, never a second copy of VPN credentials. */
@Serializable
internal data class VpnRestartRecord(
    val configurationId: String,
    val bootCount: Int,
    val windowStarted: Long,
    val restartCount: Int = 0
)

/** Durable user intent; lifecycle owner serializes calls with START/SWITCH/STOP. */
internal class VpnRestartJournal(
    private val read: () -> VpnRestartRecord?,
    private val write: (VpnRestartRecord?) -> Unit
) {
    fun remember(id: String, boot: Int, now: Long, preserveBudget: Boolean) {
        val old = read()?.takeIf { preserveBudget && it.bootCount == boot }
        write(old?.copy(configurationId = id) ?: VpnRestartRecord(id, boot, now))
    }

    fun clear() = write(null)

    fun claimRestart(boot: Int, now: Long): VpnRestartRecord? {
        val saved = read() ?: return null
        if (boot < 0 || saved.bootCount != boot || now < saved.windowStarted) {
            clear()
            return null
        }
        val count = if (now - saved.windowStarted >= STABLE_MILLIS) 0 else saved.restartCount
        if (count >= MAX_RESTARTS) {
            clear()
            return null
        }
        return saved.copy(
            windowStarted = if (count == 0) now else saved.windowStarted,
            restartCount = count + 1
        ).also(write) // Must reach disk before native startup, including a native crash.
    }

    companion object {
        private const val MAX_RESTARTS = 3
        private const val STABLE_MILLIS = 600_000L
    }
}
