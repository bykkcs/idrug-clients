package pw.idrug.connections.engine.data.model

import kotlinx.serialization.Serializable
import kotlinx.serialization.json.*
import java.util.UUID

/** A complete routing program. Never reduce it to its first outbound at runtime. */
@Serializable
data class FullProxyProfile(
    val xray: JsonObject,
    val resourcesId: String? = null
) {
    val hasRoutingRules: Boolean get() = ((xray["routing"] as? JsonObject)?.get("rules") as? JsonArray)?.isNotEmpty() == true
    val automatic: Boolean get() = (xray["routing"] as? JsonObject)
        ?.get("balancers")?.let { it is JsonArray && it.isNotEmpty() } == true
    val description: String? get() = (xray["meta"] as? JsonObject)
        ?.get("serverDescription")?.jsonPrimitive?.contentOrNull

    companion object {
        fun fromJson(raw: JsonObject, resourcesId: String? = null): ProxyConfiguration {
            require(raw["outbounds"] is JsonArray && raw["inbounds"] is JsonArray) {
                "Неполная JSON-конфигурация"
            }
            val outs = raw.getValue("outbounds").jsonArray
            require(outs.size in 1..64 && raw.toString().toByteArray().size <= 512 * 1024) {
                "Слишком большая конфигурация"
            }
            val proxy = outs.map { it.jsonObject }.firstOrNull {
                it["protocol"]?.jsonPrimitive?.content !in setOf("freedom", "blackhole", "dns", "loopback")
            } ?: error("JSON не содержит прокси-подключения")
            val protocol = proxy["protocol"]?.jsonPrimitive?.content
            require(protocol == "vless") { "Полные JSON-профили этого протокола пока не поддерживаются" }
            val entry = proxy.getValue("settings").jsonObject.getValue("vnext").jsonArray.first().jsonObject
            val user = entry.getValue("users").jsonArray.first().jsonObject
            val name = (raw["remarks"] as? JsonPrimitive)?.contentOrNull
                ?: proxy["tag"]?.jsonPrimitive?.content ?: "JSON"
            require(name.length in 1..256 && name.none { it.code < 32 })
            val address = entry.getValue("address").jsonPrimitive.content
            val port = entry.getValue("port").jsonPrimitive.int
            require(address.isNotBlank() && port in 1..65535)
            val uuid = UUID.fromString(user.getValue("id").jsonPrimitive.content)
            // Endpoint/policy updates keep selection; distinct accounts cannot collide.
            val id = UUID.nameUUIDFromBytes("full-v1:$uuid:$name".toByteArray(Charsets.UTF_8))
            return ProxyConfiguration(id = id, name = name, serverAddress = address,
                serverPort = port.toUShort(), uuid = uuid, encryption = "none",
                transport = "full", serverManagedRouting = true,
                fullProfile = FullProxyProfile(raw, resourcesId),
                locationKind = LocationClassifier.fromMetadata(raw))
        }
    }
}
