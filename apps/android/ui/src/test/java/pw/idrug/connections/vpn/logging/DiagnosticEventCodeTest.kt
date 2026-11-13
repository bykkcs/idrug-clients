package pw.idrug.connections.vpn.logging

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DiagnosticEventCodeTest {
    @Test fun `successful DNS status is not a failure`() {
        assertNull(DiagnosticEventCode.fromMessage("dns lookup failed=false"))
    }
    @Test fun `DNS failures remain classified`() {
        assertEquals(DiagnosticEventCode.DNS_FAILURE, DiagnosticEventCode.fromMessage("dns lookup failed=true"))
        assertEquals(DiagnosticEventCode.DNS_FAILURE, DiagnosticEventCode.fromMessage("dns resolver error"))
    }
}
