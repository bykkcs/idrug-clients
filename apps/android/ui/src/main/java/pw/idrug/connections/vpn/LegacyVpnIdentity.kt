package pw.idrug.connections.vpn

import java.net.InetAddress

/** Only a nonempty configured identity can identify a legacy VPN interface. */
internal fun matchesLegacyVpnAddresses(expected: Set<InetAddress>, observed: Set<InetAddress>): Boolean =
    expected.isNotEmpty() && observed.containsAll(expected)
