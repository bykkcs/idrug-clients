package pw.idrug.connections.connection

import org.junit.Assert.assertEquals
import org.junit.Test
import pw.idrug.connections.vpn.IDrugVpnService.LifecycleState

class ConnectionStartWaitPolicyTest {
    private fun decision(
        current: Boolean = true,
        rejected: Boolean = false,
        accepted: Boolean = true,
        nonce: Long? = 7,
        running: Boolean = false,
        deferred: Boolean = false,
        lifecycle: LifecycleState? = LifecycleState.CONNECTING,
        expired: Boolean = false
    ) = connectionStartWaitDecision(current, rejected, accepted, 7, nonce,
        running, deferred, lifecycle, expired)

    @Test fun `accepted offline start releases waiter without claiming connected`() {
        assertEquals(ConnectionStartWaitDecision.WAITING_NETWORK, decision(deferred = true))
    }

    @Test fun `forty second deadline cannot cancel an accepted network wait`() {
        assertEquals(ConnectionStartWaitDecision.WAITING_NETWORK, decision(deferred = true, expired = true))
    }

    @Test fun `manual stop wins over pending network start`() {
        assertEquals(ConnectionStartWaitDecision.FAILED, decision(current = false, deferred = true))
    }

    @Test fun `superseded nonce cannot keep an old start alive`() {
        assertEquals(ConnectionStartWaitDecision.FAILED, decision(nonce = 8, deferred = true))
    }

    @Test fun `unaccepted service state cannot acknowledge another command`() {
        assertEquals(ConnectionStartWaitDecision.WAIT, decision(accepted = false, nonce = 8, deferred = true))
    }

    @Test fun `permission rejection wins over a deferred snapshot`() {
        assertEquals(ConnectionStartWaitDecision.FAILED, decision(rejected = true, deferred = true))
    }

    @Test fun `native initialization still has a finite deadline`() {
        assertEquals(ConnectionStartWaitDecision.WAIT, decision())
        assertEquals(ConnectionStartWaitDecision.FAILED, decision(expired = true))
    }

    @Test fun `network return may already have completed the start`() {
        assertEquals(ConnectionStartWaitDecision.RUNNING,
            decision(running = true, lifecycle = LifecycleState.CONNECTED, expired = true))
    }

    @Test fun `terminal service failure cannot masquerade as waiting for network`() {
        assertEquals(ConnectionStartWaitDecision.FAILED,
            decision(deferred = true, lifecycle = LifecycleState.ERROR))
        assertEquals(ConnectionStartWaitDecision.FAILED,
            decision(deferred = true, lifecycle = LifecycleState.IDLE))
    }

    @Test fun `stopping service cannot defer the timeout`() {
        assertEquals(ConnectionStartWaitDecision.FAILED,
            decision(deferred = true, lifecycle = LifecycleState.STOPPING, expired = true))
    }
}
