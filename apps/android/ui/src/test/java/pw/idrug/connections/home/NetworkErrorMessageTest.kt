package pw.idrug.connections.home

import java.net.UnknownHostException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import pw.idrug.connections.R

class NetworkErrorMessageTest {
    @Test fun `missing physical network gives actionable offline message`() {
        assertEquals(R.string.error_network_offline, networkErrorMessage(UnknownHostException("private-host"), false))
    }
    @Test fun `DNS failure on existing or unknown path does not assert offline`() {
        for (available in listOf(true, null)) {
            assertEquals(R.string.error_server_unreachable, networkErrorMessage(UnknownHostException(), available))
        }
    }
    @Test fun `wrapped and legacy resolver errors hide implementation text`() {
        assertEquals(R.string.error_network_offline, networkErrorMessage(IllegalStateException(UnknownHostException()), false))
        assertEquals(R.string.error_server_unreachable, networkErrorMessage(IllegalStateException("Unable to resolve host private-host"), true))
    }
    @Test fun `unrelated errors retain their existing handling`() {
        assertNull(networkErrorMessage(IllegalArgumentException("invalid config"), false))
    }
}
