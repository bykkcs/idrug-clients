package pw.idrug.connections.vpn

/** Stable values only: address lifetimes and bandwidth updates are not path changes. */
internal data class NetworkLinkFingerprint(
    val interfaceName: String?,
    val addresses: Set<String>,
    val routes: Set<String>,
    val dnsServers: List<String>,
    val searchDomains: String?,
    val privateDnsActive: Boolean,
    val privateDnsServerName: String?
) {
    // DNS changes invalidate DnsCache in the callback, but do not invalidate
    // existing transport sockets. The native localhost resolver uses that same
    // Android network resolver; restarting the core here only destroys sessions.
    fun requiresRecoveryFrom(previous: NetworkLinkFingerprint): Boolean =
        interfaceName != previous.interfaceName ||
            !addresses.containsAll(previous.addresses) || routes != previous.routes
}
