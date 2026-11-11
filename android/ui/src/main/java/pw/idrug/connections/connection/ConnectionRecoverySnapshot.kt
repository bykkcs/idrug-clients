package pw.idrug.connections.connection

import java.util.UUID

/** Presentation of an existing operation; observing it never initiates network work. */
enum class ConnectionRecoveryStage {
    NONE,
    WAITING_NETWORK,
    RECONNECTING,
    CHECKING_RESERVE,
    WAITING_RESERVE,
    STOPPING
}

data class ConnectionRecoverySnapshot(
    val stage: ConnectionRecoveryStage = ConnectionRecoveryStage.NONE,
    val activeConfigurationId: UUID? = null,
    val targetConfigurationId: UUID? = null,
    val ownsResources: Boolean = false
)

/** A missing physical route differs from a failed server or a provisional reserve. */
internal fun connectionRecoveryStage(
    stopping: Boolean,
    ownsResources: Boolean,
    physicalPathAvailable: Boolean?,
    checkingReserve: Boolean,
    waitingReserve: Boolean,
    recoveringNetwork: Boolean
): ConnectionRecoveryStage = when {
    stopping -> ConnectionRecoveryStage.STOPPING
    ownsResources && physicalPathAvailable == false -> ConnectionRecoveryStage.WAITING_NETWORK
    checkingReserve -> ConnectionRecoveryStage.CHECKING_RESERVE
    waitingReserve -> ConnectionRecoveryStage.WAITING_RESERVE
    recoveringNetwork -> ConnectionRecoveryStage.RECONNECTING
    else -> ConnectionRecoveryStage.NONE
}
