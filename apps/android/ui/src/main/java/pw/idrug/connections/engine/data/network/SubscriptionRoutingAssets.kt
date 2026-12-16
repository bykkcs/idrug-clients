package pw.idrug.connections.engine.data.network

import kotlinx.serialization.json.*
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.xray.XrayOutboundConverter

internal object SubscriptionRoutingAssets {
    suspend fun parse(body: String, header: String?, download: suspend (String, Int) -> ByteArray): SubscriptionProfileParser.Document {
        if (header == null) return SubscriptionProfileParser.parseDocument(body)
        val root = if (body.trimStart().startsWith("{") || body.trimStart().startsWith("["))
            Json.parseToJsonElement(body) else null
        if ((root as? JsonObject)?.get("type") == JsonPrimitive("idrug-full-profiles"))
            return SubscriptionProfileParser.parseDocument(body)
        val prefix = "incy://autorouting/onadd/"
        require(header.startsWith(prefix)) { "Неизвестный формат ссылки на правила подписки" }
        val metadata = Json.parseToJsonElement(download(header.removePrefix(prefix), 512 * 1024).decodeToString()).jsonObject
        val entries = when (root) {
            is JsonArray -> root.toList()
            is JsonObject -> listOf(root)
            else -> SubscriptionProfileParser.parseDocument(body).profiles.map { config ->
                require(config.outboundProtocol == OutboundProtocol.VLESS) { "Внешняя маршрутизация требует VLESS или полного JSON" }
                val proxy = XrayOutboundConverter.convert(config)
                buildJsonObject {
                    put("remarks", config.name); put("inbounds", JsonArray(emptyList()))
                    put("outbounds", JsonArray(listOf(JsonObject(proxy + ("tag" to JsonPrimitive("proxy"))))))
                }
            }
        }
        val profiles = entries.map { element ->
            val profile = element.jsonObject
            if (profile["outbounds"] !is JsonArray ||
                ((profile["routing"] as? JsonObject)?.get("rules") as? JsonArray)?.isNotEmpty() == true) profile
            else withRoutes(profile, metadata)
        }
        val tables = mutableMapOf<String, JsonElement>()
        for ((kind, field, marker) in listOf(Triple("domain", "Geositeurl", "geosite:"), Triple("ip", "Geoipurl", "geoip:"))) {
            val codes = profiles.flatMap { profile ->
                ((profile["routing"] as? JsonObject)?.get("rules") as? JsonArray).orEmpty().flatMap { rule ->
                    (rule.jsonObject[kind] as? JsonArray).orEmpty().map { it.jsonPrimitive.content }
                }
            }.filter { it.startsWith(marker) }.map { it.removePrefix(marker) }.toSet()
            tables[kind] = if (codes.isEmpty()) JsonObject(emptyMap()) else {
                require(codes.size <= 32)
                val url = metadata[field]?.jsonPrimitive?.content ?: error("В профиле нет адреса геофайла")
                SubscriptionGeoTable.decode(download(url, 16 * 1024 * 1024), kind == "domain", codes)
            }
        }
        return SubscriptionProfileParser.parseDocument(buildJsonObject {
            put("type", "idrug-full-profiles"); put("version", 1)
            put("resources", JsonObject(tables)); put("profiles", JsonArray(profiles))
        }.toString())
    }

    private fun withRoutes(profile: JsonObject, metadata: JsonObject): JsonObject {
        val outs = profile.getValue("outbounds").jsonArray.toMutableList()
        fun tag(protocol: String, name: String): String {
            val existing = outs.firstOrNull { it.jsonObject["protocol"] == JsonPrimitive(protocol) }
            if (existing != null) return existing.jsonObject.getValue("tag").jsonPrimitive.content
            require(outs.none { it.jsonObject["tag"] == JsonPrimitive(name) })
            outs += buildJsonObject { put("tag", name); put("protocol", protocol) }
            return name
        }
        val targets = mapOf("Block" to tag("blackhole", "profile-block"), "Proxy" to outs.first().jsonObject.getValue("tag").jsonPrimitive.content,
            "Direct" to tag("freedom", "profile-direct"))
        val rules = buildJsonArray {
            for ((suffix, kind) in listOf("Sites" to "domain", "Ip" to "ip")) for ((action, target) in targets) {
                val values = metadata[action + suffix] as? JsonArray ?: continue
                if (values.isNotEmpty()) add(buildJsonObject {
                    put("type", "field"); put(kind, values); put("outboundTag", target)
                })
            }
            val global = metadata.getValue("GlobalProxy").jsonPrimitive.content.toBooleanStrict()
            add(buildJsonObject { put("type", "field"); put("network", "tcp,udp")
                put("outboundTag", targets.getValue(if (global) "Proxy" else "Direct")) })
        }
        val dns = profile["dns"] ?: buildJsonObject {
            val servers = listOf("RemoteDNSDomain", "RemoteDNSIP").mapNotNull {
                metadata[it]?.jsonPrimitive?.content?.takeIf(String::isNotBlank)
            }.distinct()
            require(servers.isNotEmpty()) { "В правилах подписки не указан DNS" }
            put("servers", JsonArray(servers.map(::JsonPrimitive)))
        }
        return JsonObject(profile + mapOf("dns" to dns, "outbounds" to JsonArray(outs), "routing" to buildJsonObject {
            put("rules", rules); metadata["DomainStrategy"]?.let { put("domainStrategy", it) }
        }))
    }
}
