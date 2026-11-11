package pw.idrug.connections.connection

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.assertThrows
import org.junit.Test
import pw.idrug.connections.vpn.IDrugVpnService

class ConnectionControllerLifecycleTest {
    @Test
    fun `empty only-selected routing cannot become an all-app tunnel`() {
        assertThrows(IllegalArgumentException::class.java) {
            AppRoutingSettings(
                mode = AppRoutingMode.ONLY_SELECTED,
                selectedApplications = emptyList()
            ).requireSafeForConnection()
        }
    }

    @Test
    fun `service lifecycle maps stopping without optimistic disconnect`() {
        assertEquals(
            ConnectionState.DISCONNECTING,
            mapConnectionState(IDrugVpnService.LifecycleState.STOPPING)
        )
        assertEquals(
            ConnectionState.CONNECTING,
            mapConnectionState(IDrugVpnService.LifecycleState.PREPARING)
        )
        assertEquals(
            ConnectionState.DISCONNECTED,
            mapConnectionState(IDrugVpnService.LifecycleState.IDLE)
        )
    }

    @Test
    fun `only resource free final idle may release retained binder`() {
        assertTrue(
            mayReleaseTerminalBinding(
                lifecycleState = IDrugVpnService.LifecycleState.IDLE,
                hasActiveResources = false,
                hasPendingConnect = false
            )
        )
        assertFalse(
            mayReleaseTerminalBinding(
                lifecycleState = IDrugVpnService.LifecycleState.IDLE,
                hasActiveResources = true,
                hasPendingConnect = false
            )
        )
        assertFalse(
            mayReleaseTerminalBinding(
                lifecycleState = IDrugVpnService.LifecycleState.STOPPING,
                hasActiveResources = false,
                hasPendingConnect = false
            )
        )
    }

    @Test
    fun `late idle cannot release binder reserved by pending connect`() {
        assertFalse(
            mayReleaseTerminalBinding(
                lifecycleState = IDrugVpnService.LifecycleState.IDLE,
                hasActiveResources = false,
                hasPendingConnect = true
            )
        )
    }
}
