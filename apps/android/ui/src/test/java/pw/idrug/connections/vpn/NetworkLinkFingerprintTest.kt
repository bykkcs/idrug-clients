package pw.idrug.connections.vpn

import org.junit.Assert.*
import org.junit.Test

class NetworkLinkFingerprintTest {
    private val baseline = NetworkLinkFingerprint("wlan0", setOf("192.0.2.4/24"),
        setOf("0.0.0.0/0|192.0.2.1|wlan0|1"), listOf("1.1.1.1"), null, false, null)
    @Test fun `new address replacing old address recovers same Network ID`() {
        assertTrue(baseline.copy(addresses = setOf("192.0.2.8/24")).requiresRecoveryFrom(baseline))
    }
    @Test fun `gateway change recovers same Network ID`() {
        assertTrue(baseline.copy(routes = setOf("0.0.0.0/0|192.0.2.2|wlan0|1")).requiresRecoveryFrom(baseline))
    }
    @Test fun `adding temporary IPv6 does not disrupt working IPv4 streams`() {
        assertFalse(baseline.copy(addresses = baseline.addresses + "2001:db8::5/64").requiresRecoveryFrom(baseline))
    }
    @Test fun `DNS settings refresh resolution without breaking established streams`() {
        assertFalse(baseline.copy(dnsServers = listOf("9.9.9.9")).requiresRecoveryFrom(baseline))
        assertFalse(baseline.copy(privateDnsActive = true, privateDnsServerName = "dns.example").requiresRecoveryFrom(baseline))
        assertFalse(baseline.copy(searchDomains = "carrier.example").requiresRecoveryFrom(baseline))
        assertNotEquals(baseline, baseline.copy(dnsServers = listOf("9.9.9.9")))
        assertFalse(baseline.copy().requiresRecoveryFrom(baseline))
    }
}
