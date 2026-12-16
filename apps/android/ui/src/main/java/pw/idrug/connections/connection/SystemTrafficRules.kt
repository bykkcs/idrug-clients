package pw.idrug.connections.connection

import android.content.SharedPreferences

enum class SystemTrafficRule(
    val preferenceKey: String,
    val defaultEnabled: Boolean
) {
    TRAFFIC_SNIFFING("trafficSniffEnabled", true),
    DNS_HIJACK("dnsHijackEnabled", true),
    // ICMP passthrough is diagnostic functionality, not a requirement for
    // normal app traffic. Keep the fresh-install path smaller and opt in when
    // ping through the physical network is actually needed.
    ICMP_BYPASS("icmpBypassEnabled", false),
    // Native UDP/443 avoids forcing a second TCP connection attempt and is the
    // faster default when the selected proxy supports UDP.
    BLOCK_QUIC("blockQuicEnabled", false),
    BLOCK_ADS("blockAdsEnabled", false),
    // Xray itself defaults Mux to off. Aggregation can reduce handshake count,
    // but a stale carrier connection after device sleep stalls every logical
    // stream sharing it, so reliability and low idle work win by default.
    MUX("muxEnabled", false),
    XUDP("xudpEnabled", false)
}

data class SystemTrafficRuleSettings(
    val trafficSniffing: Boolean = SystemTrafficRule.TRAFFIC_SNIFFING.defaultEnabled,
    val dnsHijack: Boolean = SystemTrafficRule.DNS_HIJACK.defaultEnabled,
    val icmpBypass: Boolean = SystemTrafficRule.ICMP_BYPASS.defaultEnabled,
    val blockQuic: Boolean = SystemTrafficRule.BLOCK_QUIC.defaultEnabled,
    val blockAds: Boolean = SystemTrafficRule.BLOCK_ADS.defaultEnabled,
    val muxEnabled: Boolean = SystemTrafficRule.MUX.defaultEnabled,
    val xudpEnabled: Boolean = SystemTrafficRule.XUDP.defaultEnabled
) {
    fun enabled(rule: SystemTrafficRule): Boolean = when (rule) {
        SystemTrafficRule.TRAFFIC_SNIFFING -> trafficSniffing
        SystemTrafficRule.DNS_HIJACK -> dnsHijack
        SystemTrafficRule.ICMP_BYPASS -> icmpBypass
        SystemTrafficRule.BLOCK_QUIC -> blockQuic
        SystemTrafficRule.BLOCK_ADS -> blockAds
        SystemTrafficRule.MUX -> muxEnabled
        SystemTrafficRule.XUDP -> xudpEnabled
    }

    companion object {
        fun read(preferences: SharedPreferences): SystemTrafficRuleSettings {
            val muxEnabled = preferences.getBoolean(
                SystemTrafficRule.MUX.preferenceKey,
                SystemTrafficRule.MUX.defaultEnabled
            )
            return SystemTrafficRuleSettings(
                trafficSniffing = preferences.getBoolean(
                    SystemTrafficRule.TRAFFIC_SNIFFING.preferenceKey,
                    SystemTrafficRule.TRAFFIC_SNIFFING.defaultEnabled
                ),
                dnsHijack = preferences.getBoolean(
                    SystemTrafficRule.DNS_HIJACK.preferenceKey,
                    SystemTrafficRule.DNS_HIJACK.defaultEnabled
                ),
                icmpBypass = preferences.getBoolean(
                    SystemTrafficRule.ICMP_BYPASS.preferenceKey,
                    SystemTrafficRule.ICMP_BYPASS.defaultEnabled
                ),
                blockQuic = preferences.getBoolean(
                    SystemTrafficRule.BLOCK_QUIC.preferenceKey,
                    SystemTrafficRule.BLOCK_QUIC.defaultEnabled
                ),
                blockAds = preferences.getBoolean(
                    SystemTrafficRule.BLOCK_ADS.preferenceKey,
                    SystemTrafficRule.BLOCK_ADS.defaultEnabled
                ),
                muxEnabled = muxEnabled,
                xudpEnabled = muxEnabled && preferences.getBoolean(
                    SystemTrafficRule.XUDP.preferenceKey,
                    SystemTrafficRule.XUDP.defaultEnabled
                )
            )
        }
    }
}
