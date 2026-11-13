package pw.idrug.connections.engine.xray

import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull

/** Socket timers, not HTTP/2 or transport-level ping timers. Units follow pinned Xray. */
internal object XraySocketPolicy {
    // Five minutes of silence can outlive a mobile NAT mapping while Android
    // still advertises the same Network. Keep idle transports reachable and
    // let the existing TCP_USER_TIMEOUT retire unresponsive sockets.
    private const val KEEPALIVE_IDLE_SECONDS = 30
    private const val KEEPALIVE_INTERVAL_SECONDS = 10
    private const val USER_TIMEOUT_MILLIS = 12_000
    private val tcpProtocols = setOf("vless", "trojan", "socks", "shadowsocks", "freedom")

    fun apply(outbound: JsonObject): JsonObject {
        if ((outbound["protocol"] as? JsonPrimitive)?.contentOrNull !in tcpProtocols) return outbound
        val direct = (outbound["protocol"] as? JsonPrimitive)?.contentOrNull == "freedom"
        return JsonObject(outbound + ("streamSettings" to applyStream(outbound["streamSettings"] as? JsonObject, direct = direct)))
    }

    private fun applyStream(source: JsonObject?, depth: Int = 0, direct: Boolean = false): JsonObject {
        require(depth < 8) { "Nested transport settings exceed supported depth" }
        val stream = source?.toMutableMap() ?: linkedMapOf()
        val transport = (stream["network"] as? JsonPrimitive)?.contentOrNull.orEmpty()
        val alpn = (stream["tlsSettings"] as? JsonObject)?.get("alpn") as? JsonArray
        val udpOnly = transport in setOf("kcp", "mkcp", "hysteria", "quic") ||
            (transport in setOf("xhttp", "splithttp") && alpn?.singleOrNull() == JsonPrimitive("h3"))
        if (!udpOnly) {
            val options = (stream["sockopt"] as? JsonObject)?.toMutableMap() ?: linkedMapOf()
            fun number(key: String): Int? = (options[key] as? JsonPrimitive)?.intOrNull
            val idle = number("tcpKeepAliveIdle")
            val interval = number("tcpKeepAliveInterval")
            // Xray rejects opposite signs. An explicit disable must not be paired
            // with a positive default; zero otherwise means the undesired 45s default.
            if ((idle ?: 0) < 0 || (interval ?: 0) < 0) {
                require((idle ?: 0) <= 0 && (interval ?: 0) <= 0) { "Conflicting TCP keepalive settings" }
                options["tcpKeepAliveIdle"] = JsonPrimitive(-1)
                options["tcpKeepAliveInterval"] = JsonPrimitive(-1)
            } else {
                options["tcpKeepAliveIdle"] = JsonPrimitive(idle?.takeIf { it > 0 } ?: if (direct) 300 else KEEPALIVE_IDLE_SECONDS)
                options["tcpKeepAliveInterval"] = JsonPrimitive(interval?.takeIf { it > 0 } ?: if (direct) 60 else KEEPALIVE_INTERVAL_SECONDS)
            }
            options.putIfAbsent("tcpUserTimeout", JsonPrimitive(USER_TIMEOUT_MILLIS))
            stream["sockopt"] = JsonObject(options)
        }
        // XHTTP downloads may dial through a distinct StreamConfig. Its socket
        // options are independent unless penetrate=true; normalize both forms
        // accepted by the pinned converter (direct settings and extra).
        for (key in listOf("xhttpSettings", "splithttpSettings")) {
            val settings = stream[key] as? JsonObject ?: continue
            fun downloads(value: JsonObject): JsonObject {
                val download = value["downloadSettings"] as? JsonObject ?: return value
                return JsonObject(value + ("downloadSettings" to applyStream(download, depth + 1)))
            }
            var normalized = downloads(settings)
            (normalized["extra"] as? JsonObject)?.let {
                normalized = JsonObject(normalized + ("extra" to downloads(it)))
            }
            stream[key] = normalized
        }
        return JsonObject(stream)
    }
}
