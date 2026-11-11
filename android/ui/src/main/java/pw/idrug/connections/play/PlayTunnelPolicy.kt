package pw.idrug.connections.play

import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.data.model.ProxyConfiguration

/** Validates user/server supplied endpoints, NOT the internal loopback AWG bridge. */
object PlayTunnelPolicy {
    private val authenticatedCiphers = setOf(
        "aes-128-gcm", "aes-256-gcm", "chacha20-ietf-poly1305",
        "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm", "2022-blake3-chacha20-poly1305"
    )

    fun accepts(config: ProxyConfiguration): Boolean = accepts(config, 0)

    private fun accepts(config: ProxyConfiguration, depth: Int): Boolean {
        if (depth > 8) return false
        config.fullProfile?.let { full ->
            return runCatching {
                val outbounds = full.xray["outbounds"] as kotlinx.serialization.json.JsonArray
                outbounds.all { element ->
                    val outbound = element as kotlinx.serialization.json.JsonObject
                    val protocol = (outbound["protocol"] as? kotlinx.serialization.json.JsonPrimitive)?.content
                    if (protocol in setOf("freedom", "blackhole")) true
                    else if (protocol != "vless") false
                    else {
                        val stream = outbound["streamSettings"] as kotlinx.serialization.json.JsonObject
                        val security = (stream["security"] as? kotlinx.serialization.json.JsonPrimitive)?.content
                        security == "reality" && stream["realitySettings"] is kotlinx.serialization.json.JsonObject ||
                            security == "tls" && (stream["tlsSettings"] as? kotlinx.serialization.json.JsonObject)
                                ?.get("allowInsecure")?.let { (it as kotlinx.serialization.json.JsonPrimitive).content != "true" } != false
                    }
                }
            }.getOrDefault(false)
        }
        val secure = when (config.outboundProtocol) {
            OutboundProtocol.VLESS -> when (config.security) {
                "tls" -> config.tls?.allowInsecure == false
                "reality" -> config.reality != null
                else -> false
            }
            OutboundProtocol.TROJAN -> config.trojanTls?.allowInsecure == false
            OutboundProtocol.SHADOWSOCKS -> config.ssMethod in authenticatedCiphers
            OutboundProtocol.AMNEZIA_WG -> !config.amneziaWgConfig.isNullOrBlank()
            // These imported formats have no verified encrypted outbound path in this release.
            OutboundProtocol.SOCKS5, OutboundProtocol.NAIVE_HTTP11, OutboundProtocol.NAIVE_HTTP2 -> false
        }
        return secure && config.chain.orEmpty().all { accepts(it, depth + 1) }
    }
}
