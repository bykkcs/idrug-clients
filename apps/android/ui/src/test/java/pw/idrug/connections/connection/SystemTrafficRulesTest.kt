package pw.idrug.connections.connection

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SystemTrafficRulesTest {
    @Test
    fun `fresh install restores legacy traffic rule defaults`() {
        val defaults = SystemTrafficRuleSettings()

        assertTrue(defaults.trafficSniffing)
        assertFalse(defaults.icmpBypass)
        assertFalse(defaults.blockQuic)
        assertFalse(defaults.blockAds)
        assertFalse(defaults.muxEnabled)
        assertFalse(defaults.xudpEnabled)
        assertTrue(defaults.dnsHijack)
        assertFalse(SystemTrafficRule.entries.any { it.preferenceKey == "ipv6DnsEnabled" })
    }
}
