package pw.idrug.connections.vpn

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class VpnLifecyclePolicyTest {
    @Test
    fun `connection command requires a positive nonce`() {
        assertFalse(VpnLifecyclePolicy.isValidConnectionNonce(Long.MIN_VALUE))
        assertFalse(VpnLifecyclePolicy.isValidConnectionNonce(-1L))
        assertFalse(VpnLifecyclePolicy.isValidConnectionNonce(0L))
        assertTrue(VpnLifecyclePolicy.isValidConnectionNonce(1L))
        assertTrue(VpnLifecyclePolicy.isValidConnectionNonce(Long.MAX_VALUE))
    }

    @Test
    fun `switch cleanup is continuous and retains foreground ownership`() {
        val disposition = VpnLifecyclePolicy.cleanupDisposition(
            restartAfterCleanup = true,
            preserveDiagnosticError = false
        )

        assertTrue(disposition.restartConnection)
        assertFalse(disposition.publishIdle)
        assertFalse(disposition.removeForeground)
        assertTrue(disposition.clearDiagnosticError)
    }

    @Test
    fun `fatal cleanup publishes idle but preserves diagnostic error`() {
        val disposition = VpnLifecyclePolicy.cleanupDisposition(
            restartAfterCleanup = false,
            preserveDiagnosticError = true
        )

        assertFalse(disposition.restartConnection)
        assertTrue(disposition.publishIdle)
        assertTrue(disposition.removeForeground)
        assertFalse(disposition.clearDiagnosticError)
    }

    @Test
    fun `latest stop owns state and may stop service`() {
        val decision = VpnLifecyclePolicy.stopFinalization(
            completedRequest = 7L,
            latestRequest = 7L,
            stopServiceRequested = true
        )

        assertTrue(decision.ownsLatestRequest)
        assertTrue(decision.stopService)
    }

    @Test
    fun `stale stop cannot clear state or stop newer request`() {
        val decision = VpnLifecyclePolicy.stopFinalization(
            completedRequest = 7L,
            latestRequest = 8L,
            stopServiceRequested = true
        )

        assertFalse(decision.ownsLatestRequest)
        assertFalse(decision.stopService)
    }

    @Test
    fun `resource-only cleanup never stops service`() {
        val decision = VpnLifecyclePolicy.stopFinalization(
            completedRequest = 9L,
            latestRequest = 9L,
            stopServiceRequested = false
        )

        assertTrue(decision.ownsLatestRequest)
        assertFalse(decision.stopService)
    }

    @Test
    fun `same config cannot acknowledge a newer command with old nonce`() {
        assertFalse(
            VpnLifecyclePolicy.isConnectionAcknowledged(
                isRunning = true,
                expectedNonce = 12L,
                acknowledgedNonce = 11L
            )
        )
        assertTrue(
            VpnLifecyclePolicy.isConnectionAcknowledged(
                isRunning = true,
                expectedNonce = 12L,
                acknowledgedNonce = 12L
            )
        )
    }

    @Test
    fun `cold start can never be inferred as switch from stale resources`() {
        assertFalse(
            VpnLifecyclePolicy.shouldSwitchGeneration(
                explicitSwitch = false,
                routingUnchanged = true,
                serviceOwnsVpn = true
            )
        )
    }

    @Test
    fun `explicit switch preserves tun only when routing and owner are stable`() {
        assertTrue(
            VpnLifecyclePolicy.shouldSwitchGeneration(
                explicitSwitch = true,
                routingUnchanged = true,
                serviceOwnsVpn = true
            )
        )
        assertFalse(
            VpnLifecyclePolicy.shouldSwitchGeneration(
                explicitSwitch = true,
                routingUnchanged = false,
                serviceOwnsVpn = true
            )
        )
        assertFalse(
            VpnLifecyclePolicy.shouldSwitchGeneration(
                explicitSwitch = true,
                routingUnchanged = true,
                serviceOwnsVpn = false
            )
        )
    }
}
