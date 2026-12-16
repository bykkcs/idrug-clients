package pw.idrug.connections.vpn

import pw.idrug.connections.connection.SystemTrafficRule

internal enum class VpnRuntimeApplyScope {
    ROUTING,
    XRAY,
    HEV,
    WEBSITE,
    TUN;

    val publicName: String
        get() = when (this) { ROUTING, WEBSITE -> name; else -> "SETTINGS" }
}

/** Smallest runtime component that must change for one preference. */
internal fun runtimeApplyScopeForPreference(key: String?): VpnRuntimeApplyScope? = when (key) {
    "routingChanged" -> VpnRuntimeApplyScope.ROUTING
    // Changing the website routing mode invalidates existing SOCKS sessions.
    // Rebuild TUN + HEV after Xray so apps cannot retain sockets that belonged
    // to the previous global/Smart routing table.
    pw.idrug.connections.connection.WebsiteRoutingPreferenceKeys.OVERLAY_FULL_PROFILE, "proxyMode" -> VpnRuntimeApplyScope.WEBSITE
    SystemTrafficRule.TRAFFIC_SNIFFING.preferenceKey,
    SystemTrafficRule.DNS_HIJACK.preferenceKey,
    SystemTrafficRule.BLOCK_QUIC.preferenceKey,
    SystemTrafficRule.MUX.preferenceKey,
    SystemTrafficRule.XUDP.preferenceKey -> VpnRuntimeApplyScope.XRAY
    SystemTrafficRule.ICMP_BYPASS.preferenceKey -> VpnRuntimeApplyScope.HEV
    "dnsProvider" -> VpnRuntimeApplyScope.TUN
    else -> null
}
