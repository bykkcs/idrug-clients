package pw.idrug.connections.vpn.logging

import org.junit.Assert.*
import org.junit.Test

class RecoveryDiagnosticEventTest {
    @Test fun `network recovery stage survives privacy-safe journal conversion`() {
        assertEquals(DiagnosticEventCode.NETWORK_RECOVERY_START,
            DiagnosticEventCode.fromMessage("engine network recovery begin reason=interface change tunRetained=true"))
        assertEquals(DiagnosticEventCode.NETWORK_RECOVERY_COMPLETE,
            DiagnosticEventCode.fromMessage("engine network recovery complete tunRetained=true"))
        assertEquals(DiagnosticEventCode.NETWORK_RECOVERY_FAILURE,
            DiagnosticEventCode.fromMessage("engine network recovery failed"))
    }

    @Test fun `health events export only a fixed verdict without destination or credential`() {
        assertEquals(DiagnosticEventCode.TUNNEL_HEALTH_SUCCESS,
            DiagnosticEventCode.fromMessage("active tunnel health success"))
        assertEquals(DiagnosticEventCode.TUNNEL_HEALTH_FAILURE,
            DiagnosticEventCode.fromMessage("active tunnel health failure"))
        assertNull(DiagnosticEventCode.fromMessage("active tunnel health success token=private"))
    }
}
