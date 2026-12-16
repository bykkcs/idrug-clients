package pw.idrug.connections.vpn

import java.net.InetAddress
import org.junit.Assert.*
import org.junit.Test

class LegacyVpnIdentityTest {
    private fun address(value: String) = InetAddress.getByName(value)

    @Test fun emptyIdentityCannotMatchAnyVisibleVpn() {
        assertFalse(matchesLegacyVpnAddresses(emptySet(), setOf(address("192.0.2.2"))))
        assertFalse(matchesLegacyVpnAddresses(emptySet(), emptySet()))
    }

    @Test fun everyConfiguredAddressMustBelongToTheInterface() {
        val expected = setOf(address("192.0.2.2"), address("2001:db8::2"))
        assertFalse(matchesLegacyVpnAddresses(expected, setOf(address("192.0.2.2"))))
        assertFalse(matchesLegacyVpnAddresses(expected, setOf(address("192.0.2.3"), address("2001:db8::2"))))
        assertTrue(matchesLegacyVpnAddresses(expected, expected + address("fe80::2")))
    }

    @Test fun ipv6TextNormalizationDoesNotChangeIdentity() {
        assertTrue(matchesLegacyVpnAddresses(setOf(address("2001:db8::2")),
            setOf(address("2001:0db8:0:0:0:0:0:2"))))
    }
}
