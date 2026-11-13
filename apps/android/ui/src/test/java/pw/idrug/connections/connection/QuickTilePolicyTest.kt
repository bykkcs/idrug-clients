package pw.idrug.connections.connection

import org.junit.Assert.*
import org.junit.Test
import pw.idrug.connections.vpn.IDrugVpnService

class QuickTilePolicyTest {
    @Test fun `only an established connection lights the tile`() {
        ConnectionState.entries.forEach { state ->
            assertEquals(state == ConnectionState.CONNECTED, QuickTilePolicy.isActive(state))
        }
    }

    @Test fun `last blocked profile is skipped for an eligible fallback`() {
        assertEquals("valid", QuickTilePolicy.selectProfile("old", listOf("old", "valid")) {
            it == "valid"
        })
        assertEquals(null, QuickTilePolicy.selectProfile("old", listOf("old")) { false })
    }

    @Test fun `service failure is not masked by tile preparation`() {
        assertEquals(ConnectionState.ERROR, QuickTilePolicy.state(ConnectionState.ERROR, ConnectionState.CONNECTING, false))
    }

    @Test fun `terminal service state is visible after controller command completes`() {
        assertEquals(ConnectionState.CONNECTING, observedConnectionState(IDrugVpnService.LifecycleState.IDLE, true, ConnectionState.CONNECTING))
        val completed = observedConnectionState(IDrugVpnService.LifecycleState.IDLE, false, ConnectionState.DISCONNECTED)
        assertEquals(ConnectionState.DISCONNECTED, QuickTilePolicy.state(completed, null, false))
        assertFalse(QuickTilePolicy.isActive(completed))
    }
    @Test fun `preparing tile start remains cancellable before the service exists`() {
        val state = QuickTilePolicy.state(ConnectionState.DISCONNECTED, ConnectionState.CONNECTING, false)
        assertEquals(ConnectionState.CONNECTING, state)
        assertEquals(QuickTilePolicy.Action.STOP, QuickTilePolicy.action(state))
    }
    @Test fun `queued stop prevents a second connect and failures are visible`() {
        assertEquals(ConnectionState.DISCONNECTING, QuickTilePolicy.state(ConnectionState.CONNECTED, ConnectionState.DISCONNECTING, false))
        assertEquals(QuickTilePolicy.Action.WAIT, QuickTilePolicy.action(ConnectionState.DISCONNECTING))
        assertEquals(ConnectionState.ERROR, QuickTilePolicy.state(ConnectionState.DISCONNECTED, null, true))
        assertEquals(ConnectionState.CONNECTED, QuickTilePolicy.state(ConnectionState.CONNECTED, null, true))
    }
    @Test fun `inactive and failed tiles connect while active tiles stop`() {
        assertEquals(QuickTilePolicy.Action.CONNECT, QuickTilePolicy.action(ConnectionState.DISCONNECTED))
        assertEquals(QuickTilePolicy.Action.CONNECT, QuickTilePolicy.action(ConnectionState.ERROR))
        assertEquals(QuickTilePolicy.Action.STOP, QuickTilePolicy.action(ConnectionState.CONNECTED))
    }
    @Test fun `new binder idle must not hide pending start but real stopping remains visible`() {
        assertEquals(ConnectionState.CONNECTING, observedConnectionState(IDrugVpnService.LifecycleState.IDLE, true, ConnectionState.CONNECTING))
        assertEquals(ConnectionState.DISCONNECTING, observedConnectionState(IDrugVpnService.LifecycleState.STOPPING, true, ConnectionState.CONNECTING))
        assertEquals(ConnectionState.CONNECTED, observedConnectionState(IDrugVpnService.LifecycleState.CONNECTED, false, ConnectionState.DISCONNECTED))
    }
}
