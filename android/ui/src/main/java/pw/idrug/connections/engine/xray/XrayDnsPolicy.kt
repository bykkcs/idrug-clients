package pw.idrug.connections.engine.xray

/** IP-literal HTTPS endpoints need no local bootstrap lookup before proxying. */
internal data class XrayDnsPolicy(
    val dohServers: List<String>,
    val tcpHost: String
) {
    companion object {
        fun forProvider(provider: String?): XrayDnsPolicy = when (provider) {
            "google" -> XrayDnsPolicy(
                listOf("https://8.8.8.8/dns-query", "https://8.8.4.4/dns-query"),
                "dns.google"
            )
            "adguard" -> XrayDnsPolicy(
                listOf("https://94.140.14.14/dns-query", "https://94.140.15.15/dns-query"),
                "dns.adguard-dns.com"
            )
            else -> XrayDnsPolicy(
                listOf("https://1.1.1.1/dns-query", "https://1.0.0.1/dns-query"),
                "one.one.one.one"
            )
        }
    }
}
