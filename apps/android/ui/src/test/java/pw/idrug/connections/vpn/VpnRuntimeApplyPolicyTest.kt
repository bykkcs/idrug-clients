package pw.idrug.connections.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import pw.idrug.connections.connection.SystemTrafficRule

class VpnRuntimeApplyPolicyTest {
    @Test
    fun `preferences update only their owning datapath component`() {
        assertEquals(
            VpnRuntimeApplyScope.ROUTING,
            runtimeApplyScopeForPreference("routingChanged")
        )
        assertEquals(
            VpnRuntimeApplyScope.WEBSITE,
            runtimeApplyScopeForPreference("proxyMode")
        )
        assertEquals(
            VpnRuntimeApplyScope.XRAY,
            runtimeApplyScopeForPreference(SystemTrafficRule.BLOCK_QUIC.preferenceKey)
        )
        assertEquals(
            VpnRuntimeApplyScope.HEV,
            runtimeApplyScopeForPreference(SystemTrafficRule.ICMP_BYPASS.preferenceKey)
        )
        assertEquals(
            VpnRuntimeApplyScope.XRAY,
            runtimeApplyScopeForPreference(SystemTrafficRule.MUX.preferenceKey)
        )
        assertEquals(
            VpnRuntimeApplyScope.XRAY,
            runtimeApplyScopeForPreference(SystemTrafficRule.XUDP.preferenceKey)
        )
        assertEquals(VpnRuntimeApplyScope.TUN, runtimeApplyScopeForPreference("dnsProvider"))
        assertEquals(VpnRuntimeApplyScope.WEBSITE, runtimeApplyScopeForPreference("smartOverlayFullProfile"))
        assertNull(runtimeApplyScopeForPreference("liveUsageChip"))
    }

    @Test
    fun `internal scopes keep the existing public acknowledgement contract`() {
        assertEquals("ROUTING", VpnRuntimeApplyScope.ROUTING.publicName)
        assertEquals("SETTINGS", VpnRuntimeApplyScope.XRAY.publicName)
        assertEquals("SETTINGS", VpnRuntimeApplyScope.HEV.publicName)
        assertEquals("SETTINGS", VpnRuntimeApplyScope.TUN.publicName)
    }
}
