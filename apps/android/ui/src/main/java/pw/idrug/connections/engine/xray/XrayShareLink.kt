package pw.idrug.connections.engine.xray

import java.util.Base64
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.model.TlsFingerprint

/** Produces a share link accepted by the pinned libXray release. */
internal fun ProxyConfiguration.toXrayShareLink(): String {
    require(chain.isNullOrEmpty()) {
        "Chained profiles are not supported by this client."
    }
    require(
        outboundProtocol != OutboundProtocol.NAIVE_HTTP11 &&
            outboundProtocol != OutboundProtocol.NAIVE_HTTP2 &&
            outboundProtocol != OutboundProtocol.AMNEZIA_WG
    ) {
        "NaiveProxy profiles are not supported by Xray-core."
    }

    // Resolve on the physical Network selected by the service at dial time.
    // Keeping the hostname preserves all addresses and Go's family fallback.
    val endpointConfiguration = copy(resolvedIP = null)
    var link = endpointConfiguration.toUrl().withoutQueryParameter("idrugRouting")
    if (link.startsWith("socks5://")) {
        val payload = link.removePrefix("socks5://")
        link = if (!socks5Username.isNullOrEmpty()) {
            // The pinned libXray share parser intentionally uses the legacy
            // socks://BASE64(user:pass)@host:port form, not RFC user-info.
            // Public/imported SOCKS5 links remain unchanged; this encoding is
            // only the private bridge into libXray's converter.
            val credentials = "$socks5Username:${socks5Password.orEmpty()}"
            val encoded = Base64.getEncoder().encodeToString(
                credentials.toByteArray(Charsets.UTF_8)
            )
            val endpoint = payload.substringAfter('@')
            "socks://$encoded@$endpoint"
        } else {
            "socks://$payload"
        }
    }

    val fingerprint = when (outboundProtocol) {
        OutboundProtocol.TROJAN -> trojanTls?.fingerprint
        else -> reality?.fingerprint ?: tls?.fingerprint
    }
    return if (fingerprint == null) link else link.withQueryParameter(
        name = "fp",
        value = fingerprint.xrayName
    )
}

private val TlsFingerprint.xrayName: String
    get() = when (this) {
        TlsFingerprint.CHROME_133 -> "hellochrome_133"
        TlsFingerprint.FIREFOX_148 -> "hellofirefox_148"
        TlsFingerprint.SAFARI_26 -> "hellosafari_26_3"
        TlsFingerprint.IOS_14 -> "helloios_14"
        TlsFingerprint.EDGE_85 -> "helloedge_85"
        TlsFingerprint.ANDROID_11 -> "helloandroid_11_okhttp"
        TlsFingerprint.QQ_11 -> "helloqq_11_1"
        TlsFingerprint.BROWSER_360 -> "hello360_7_5"
        TlsFingerprint.CHROME_120 -> "hellochrome_120"
        TlsFingerprint.FIREFOX_120 -> "hellofirefox_120"
        TlsFingerprint.SAFARI_16 -> "hellosafari_16_0"
        TlsFingerprint.EDGE_106 -> "helloedge_106"
        TlsFingerprint.RANDOM -> "randomized"
    }

private fun String.withQueryParameter(name: String, value: String): String {
    val fragmentIndex = indexOf('#').takeIf { it >= 0 } ?: length
    val base = substring(0, fragmentIndex)
    val fragment = substring(fragmentIndex)
    val parameter = Regex("([?&])${Regex.escape(name)}=[^&#]*")
    val updated = if (parameter.containsMatchIn(base)) {
        parameter.replace(base) { match -> "${match.groupValues[1]}$name=$value" }
    } else {
        val separator = if ('?' in base) '&' else '?'
        "$base$separator$name=$value"
    }
    return updated + fragment
}

private fun String.withoutQueryParameter(name: String): String {
    val fragmentIndex = indexOf('#').takeIf { it >= 0 } ?: length
    val base = substring(0, fragmentIndex)
    val fragment = substring(fragmentIndex)
    val queryIndex = base.indexOf('?')
    if (queryIndex < 0) return this
    val query = base.substring(queryIndex + 1)
        .split('&')
        .filterNot { it.substringBefore('=') == name }
        .joinToString("&")
    val cleanBase = base.substring(0, queryIndex) + if (query.isEmpty()) "" else "?$query"
    return cleanBase + fragment
}
