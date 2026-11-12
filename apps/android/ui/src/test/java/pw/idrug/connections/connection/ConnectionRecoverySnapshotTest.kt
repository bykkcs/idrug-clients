package pw.idrug.connections.connection

import org.junit.Assert.assertEquals
import org.junit.Test

class ConnectionRecoverySnapshotTest {
    private fun stage(
        stopping: Boolean = false,
        owned: Boolean = true,
        physical: Boolean? = true,
        checking: Boolean = false,
        waiting: Boolean = false,
        recovering: Boolean = false
    ) = connectionRecoveryStage(stopping, owned, physical, checking, waiting, recovering)

    @Test fun `unobserved or unowned path is not a network outage`() {
        assertEquals(ConnectionRecoveryStage.NONE, stage(physical = null))
        assertEquals(ConnectionRecoveryStage.NONE, stage(owned = false, physical = false))
    }

    @Test fun `physical outage takes priority over reserve activity`() {
        assertEquals(ConnectionRecoveryStage.WAITING_NETWORK,
            stage(physical = false, checking = true, waiting = true, recovering = true))
    }

    @Test fun `stop remains actionable state even without a physical network`() {
        assertEquals(ConnectionRecoveryStage.STOPPING,
            stage(stopping = true, physical = false, checking = true, recovering = true))
    }

    @Test fun `restored physical path exposes the actual native operation`() {
        assertEquals(ConnectionRecoveryStage.RECONNECTING, stage(recovering = true))
        assertEquals(ConnectionRecoveryStage.NONE, stage())
    }

    @Test fun `candidate verification and exhausted reserves are distinct`() {
        assertEquals(ConnectionRecoveryStage.CHECKING_RESERVE, stage(checking = true))
        assertEquals(ConnectionRecoveryStage.WAITING_RESERVE, stage(waiting = true))
        assertEquals(ConnectionRecoveryStage.CHECKING_RESERVE, stage(checking = true, waiting = true))
    }
}
