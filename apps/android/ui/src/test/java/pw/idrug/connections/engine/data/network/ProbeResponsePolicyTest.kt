package pw.idrug.connections.engine.data.network

import org.junit.Assert.*
import org.junit.Test

class ProbeResponsePolicyTest {
    @Test fun `only expected HTTPS response confirms traffic`() {
        assertTrue(ProbeResponsePolicy.accepted(204, ""))
        for (status in listOf(200, 301, 302, 403, 404, 500, 503)) {
            assertFalse(ProbeResponsePolicy.accepted(status, ""))
        }
        assertFalse(ProbeResponsePolicy.accepted(204, "captive portal"))
    }
}
