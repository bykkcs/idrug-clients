package pw.idrug.connections.connection

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import pw.idrug.connections.vpn.SelectedNetworkBinding

class FailoverNetworkPathPolicyTest {
    @Test fun selectedPhysicalPathCanBeProbed() {
        assertTrue(FailoverNetworkPathPolicy.canProbe(42, 42, holdingForRecovery = false))
    }

    @Test fun ordinaryHandoverCannotProbeAnotherPath() {
        assertFalse(FailoverNetworkPathPolicy.canProbe(43, 42, holdingForRecovery = false))
        assertFalse(FailoverNetworkPathPolicy.canProbe(43, 42, holdingForRecovery = true))
    }

    @Test fun heldVpnCanProbePhysicalPathAfterCoreCleanup() {
        assertTrue(FailoverNetworkPathPolicy.canProbe(43, null, holdingForRecovery = true))
        assertFalse(FailoverNetworkPathPolicy.canProbe(43, null, holdingForRecovery = false))
    }

    @Test fun clearedSocketBindingDoesNotStrandHeldVpn() {
        val binding = SelectedNetworkBinding<Long>(
            protect = { true }, bind = { _, _ -> true }, advertise = { true }
        )
        assertTrue(binding.select(42))
        assertTrue(binding.select(null)) // stopVpnBlocking clears this before holding the fd.
        assertTrue(FailoverNetworkPathPolicy.canProbe(
            physicalHandle = 42,
            selectedHandle = binding.snapshot().network,
            holdingForRecovery = true
        ))
    }
}
