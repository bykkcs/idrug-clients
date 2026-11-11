package pw.idrug.connections.engine

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TunnelRoutePolicyTest {
    @Test
    fun `public addresses remain inside tunnel`() {
        val routes = TunnelRoutePolicy.tunneledIpv4Routes

        assertTrue(TunnelRoutePolicy.containsIpv4(routes, "1.1.1.1"))
        assertTrue(TunnelRoutePolicy.containsIpv4(routes, "8.8.8.8"))
        assertTrue(TunnelRoutePolicy.containsIpv4(routes, "162.159.192.1"))
        assertTrue(TunnelRoutePolicy.containsIpv4(routes, "211.99.96.1"))
    }

    @Test
    fun `lan cgnat loopback and link local bypass tunnel`() {
        val routes = TunnelRoutePolicy.tunneledIpv4Routes

        assertFalse(TunnelRoutePolicy.containsIpv4(routes, "10.10.10.10"))
        assertFalse(TunnelRoutePolicy.containsIpv4(routes, "100.64.1.1"))
        assertFalse(TunnelRoutePolicy.containsIpv4(routes, "127.0.0.1"))
        assertFalse(TunnelRoutePolicy.containsIpv4(routes, "172.16.0.1"))
        assertFalse(TunnelRoutePolicy.containsIpv4(routes, "192.168.1.1"))
        assertFalse(TunnelRoutePolicy.containsIpv4(routes, "169.254.10.1"))
    }

    @Test
    fun `fake ipv6 prefix has explicit tunnel route`() {
        assertTrue(
            TunnelRoutePolicy.tunneledIpv6Routes.any {
                it.address == "fc00::" && it.prefixLength == 96
            }
        )
    }
}
