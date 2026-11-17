package pw.idrug.connections.engine.xray

import kotlinx.serialization.json.*
import pw.idrug.connections.engine.data.model.FullProxyProfile

/** Preserves the provider's routing program while Android owns every local listener. */
internal object FullProfileCompiler {
    const val INBOUND = "idrug-full-in"
    const val HEALTH = "idrug-full-health"
    const val DNS = "idrug-full-dns"
    private const val MAX_EXPANDED_RULE_ENTRIES = 250_000

    /** Fallback geo-resources when a full JSON profile is imported standalone without an idrug-full-profiles envelope. */
    val defaultStandaloneResources: JsonObject = buildJsonObject {
        putJsonObject("domain") {
            put("private", JsonArray(listOf(
                "domain:localhost", "domain:local", "domain:lan", "domain:internal", "domain:home.arpa"
            ).map(::JsonPrimitive)))
            put("ru-direct", JsonArray(listOf(
                "domain:ru", "domain:su", "domain:xn--p1ai",
                "domain:yandex.ru", "domain:yandex.net", "domain:yandex.com", "domain:ya.ru",
                "domain:vk.com", "domain:vk.ru", "domain:userapi.com", "domain:gosuslugi.ru",
                "domain:sberbank.ru", "domain:tbank.ru", "domain:tinkoff.ru", "domain:alfabank.ru",
                "domain:vtb.ru", "domain:ozon.ru", "domain:wb.ru", "domain:wildberries.ru",
                "domain:avito.ru", "domain:mail.ru", "domain:ok.ru", "domain:dzen.ru",
                "domain:kinopoisk.ru", "domain:rutube.ru", "domain:2gis.ru", "domain:hh.ru",
                "domain:mos.ru", "domain:nalog.ru", "domain:pochta.ru", "domain:rzd.ru"
            ).map(::JsonPrimitive)))
            put("ru-proxy", JsonArray(listOf(
                "domain:youtube.com", "domain:googlevideo.com", "domain:ytimg.com", "domain:youtu.be",
                "domain:discord.com", "domain:discordapp.com", "domain:discordapp.net", "domain:discord.gg",
                "domain:instagram.com", "domain:cdninstagram.com", "domain:facebook.com", "domain:fbcdn.net",
                "domain:twitter.com", "domain:x.com", "domain:twimg.com", "domain:t.co",
                "domain:openai.com", "domain:chatgpt.com", "domain:oaistatic.com", "domain:oaiusercontent.com",
                "domain:anthropic.com", "domain:claude.ai", "domain:spotify.com", "domain:netflix.com",
                "domain:patreon.com", "domain:medium.com", "domain:rutracker.org", "domain:linkedin.com",
                "domain:canva.com", "domain:notion.so"
            ).map(::JsonPrimitive)))
        }
        putJsonObject("ip") {
            put("private", JsonArray(listOf(
                "10.0.0.0/8", "100.64.0.0/10", "127.0.0.0/8", "169.254.0.0/16",
                "172.16.0.0/12", "192.168.0.0/16", "::1/128", "fc00::/7", "fe80::/10"
            ).map(::JsonPrimitive)))
            put("ru-direct", JsonArray(listOf(
                "77.88.0.0/18", "87.250.224.0/19", "93.158.128.0/18",
                "95.213.0.0/16", "178.154.128.0/17", "185.32.248.0/22", "213.180.192.0/19"
            ).map(::JsonPrimitive)))
            put("ru-proxy", JsonArray(listOf(
                "149.154.160.0/20", "91.108.4.0/22", "91.108.8.0/22",
                "91.108.12.0/22", "91.108.16.0/22", "91.108.56.0/22"
            ).map(::JsonPrimitive)))
        }
    }

    /** Shared import/start contract: never publish a revision this adapter cannot run. */
    fun validate(profile: FullProxyProfile, resources: JsonObject?): JsonObject {
        val expanded = expand(profile, resources)
        val outs = expanded.getValue("outbounds").jsonArray.map { it.jsonObject }
        require(outs.first()["protocol"]?.jsonPrimitive?.content == "vless") { "Первый выход должен быть прокси" }
        val tags = outs.map { it.getValue("tag").jsonPrimitive.content }.toSet()
        val routing = expanded.getValue("routing").jsonObject
        val balancers = (routing["balancers"] as? JsonArray).orEmpty()
        require(balancers.size <= 1) { "Поддерживается одна группа автовыбора на профиль" }
        val groupTags = balancers.map { item ->
            val group = item.jsonObject
            val tag = group.getValue("tag").jsonPrimitive.content
            require(tag.isNotBlank() && tag !in tags && !tag.startsWith("idrug-full-"))
            val selectors = group.getValue("selector").jsonArray.map { it.jsonPrimitive.content }
            require(selectors.isNotEmpty() && selectors.none(String::isBlank))
            require(outs.any { o -> o["protocol"]?.jsonPrimitive?.content == "vless" &&
                selectors.any(o.getValue("tag").jsonPrimitive.content::startsWith) }) { "Пустая группа автовыбора" }
            group["fallbackTag"]?.jsonPrimitive?.content?.let { require(it in tags) { "Неизвестный резервный выход" } }
            tag
        }.toSet()
        routing.getValue("rules").jsonArray.forEach { item ->
            val rule = item.jsonObject
            val outbound = rule["outboundTag"]?.jsonPrimitive?.content
            val balancer = rule["balancerTag"]?.jsonPrimitive?.content
            require((outbound != null) != (balancer != null)) { "Правило должно выбирать один выход" }
            require(outbound == null || outbound in tags) { "Неизвестный выход правила" }
            require(balancer == null || balancer in groupTags) { "Неизвестная группа правила" }
        }
        outs.filter { it["protocol"]?.jsonPrimitive?.content == "vless" }.forEach { outbound ->
            val servers = outbound.getValue("settings").jsonObject.getValue("vnext").jsonArray
            require(servers.isNotEmpty())
            servers.forEach { entry ->
                val server = entry.jsonObject
                require(server.getValue("address").jsonPrimitive.content.isNotBlank())
                require(server.getValue("port").jsonPrimitive.int in 1..65535)
                val users = server.getValue("users").jsonArray
                require(users.isNotEmpty())
                users.forEach { java.util.UUID.fromString(it.jsonObject.getValue("id").jsonPrimitive.content) }
            }
        }
        return expanded
    }

    /** Reverse lookup survives config/mode changes; this does not select the provider's DNS. */
    internal fun persistentFakeDnsPools() = buildJsonArray {
        for (pool in listOf("198.18.0.0/15", "fc00::/96")) add(buildJsonObject {
            put("ipPool", pool); put("poolSize", 65_535)
        })
    }

    fun expand(profile: FullProxyProfile, resources: JsonObject?): JsonObject {
        val source = profile.xray
        require(source.keys.all { it in setOf("remarks", "meta", "log", "inbounds", "outbounds",
            "routing", "dns", "policy", "observatory", "burstObservatory", "stats") }) {
            "Неподдерживаемый раздел полной конфигурации"
        }
        require(source.getValue("outbounds").jsonArray.size in 1..64) { "Слишком много выходов в профиле" }
        (source["burstObservatory"] as? JsonObject)?.get("pingConfig")?.jsonObject?.get("sampling")?.let {
            val count = (it as? JsonPrimitive)?.takeUnless { value -> value.isString }?.intOrNull
            require(count != null && count <= 64) { "Слишком много замеров автовыбора в профиле" }
        }
        var expandedEntries = 0
        fun reserveEntries(count: Int) {
            require(count <= MAX_EXPANDED_RULE_ENTRIES - expandedEntries) {
                "Слишком много правил после раскрытия списков подписки"
            }
            expandedEntries += count
        }
        val tags = source.getValue("outbounds").jsonArray.map { it.jsonObject.getValue("tag").jsonPrimitive.content }
        require(tags.distinct().size == tags.size && tags.none { it.startsWith("idrug-full-") })
        source.getValue("outbounds").jsonArray.forEach { item ->
            val outbound = item.jsonObject
            require(outbound["protocol"]?.jsonPrimitive?.content in setOf("vless", "freedom", "blackhole")) {
                "Неподдерживаемый выход полной конфигурации"
            }
            require(outbound.keys.all { it in setOf("tag", "protocol", "settings", "streamSettings", "mux") })
            val stream = outbound["streamSettings"] as? JsonObject
            require(stream?.get("sockopt") == null) { "Привязкой сокетов управляет приложение" }
        }
        fun expandList(values: JsonArray, kind: String): JsonArray = JsonArray(buildList {
            values.forEach { value ->
                val text = value.jsonPrimitive.content
                val prefix = if (kind == "domain") "geosite:" else "geoip:"
                if (text.startsWith(prefix)) {
                    val code = text.removePrefix(prefix)
                    val rows = (resources?.get(kind) as? JsonObject)?.get(code) as? JsonArray
                        ?: if (resources != null && code == "private") {
                            (defaultStandaloneResources[kind] as? JsonObject)?.get("private") as? JsonArray
                        } else null
                    require(rows != null) { "Нет геоправил ${text.take(100)}. Обновите подписку" }
                    reserveEntries(rows.size)
                    addAll(rows)
                } else {
                    require(!text.startsWith("ext:")) { "Внешние геофайлы не поддерживаются" }
                    reserveEntries(1)
                    add(value)
                }
            }
        }.distinct())
        val routing = source["routing"] as? JsonObject ?: JsonObject(emptyMap())
        val rules = (routing["rules"] as? JsonArray).orEmpty().map { rule ->
            JsonObject(rule.jsonObject.toMutableMap().apply {
                (get("domain") as? JsonArray)?.let { put("domain", expandList(it, "domain")) }
                (get("ip") as? JsonArray)?.let { put("ip", expandList(it, "ip")) }
                // Foreign inbound-specific rules cannot silently stop matching after remapping.
                require(!containsKey("inboundTag")) { "Правила входов полной конфигурации не поддерживаются" }
                require(!containsKey("webhook"))
            })
        }
        require(routing["script"] == null) { "Скрипты маршрутизации не поддерживаются" }
        val dns = source["dns"] as? JsonObject ?: JsonObject(emptyMap())
        val servers = (dns["servers"] as? JsonArray).orEmpty().map { server ->
            if (server !is JsonObject) server else JsonObject(server.toMutableMap().apply {
                (get("domains") as? JsonArray)?.let { put("domains", expandList(it, "domain")) }
            })
        }
        require(servers.isNotEmpty()) { "В полной конфигурации не задан DNS" }
        return JsonObject(source + mapOf(
            "routing" to JsonObject(routing + ("rules" to JsonArray(rules))),
            "dns" to JsonObject(dns + ("servers" to JsonArray(servers)))
        ))
    }

    fun build(profile: FullProxyProfile, resources: JsonObject?, options: XrayConfigurationOptions,
        port: Int, healthPort: Int, credentials: LocalProxyCredentials, descriptor: String?): String {
        require(port in 1..65535 && healthPort in 1..65535 && port != healthPort)
        val expanded = validate(profile, resources)
        val root = expanded.toMutableMap()
        val outbounds = expanded.getValue("outbounds").jsonArray.toMutableList()
        val routing = expanded.getValue("routing").jsonObject
        val balancers = (routing["balancers"] as? JsonArray).orEmpty()
        val first = outbounds.first().jsonObject
        require(first["protocol"]?.jsonPrimitive?.content == "vless") { "Первый выход должен быть прокси" }
        val targetKey = if (balancers.isEmpty()) "outboundTag" else "balancerTag"
        val target = if (balancers.isEmpty()) first.getValue("tag") else balancers.first().jsonObject.getValue("tag")
        require(balancers.size <= 1) { "Поддерживается одна группа автовыбора на профиль" }
        fun output(protocol: String, fallback: String): JsonPrimitive {
            val existing = outbounds.firstOrNull { it.jsonObject["protocol"]?.jsonPrimitive?.content == protocol }
            if (existing != null) return existing.jsonObject.getValue("tag").jsonPrimitive
            outbounds += buildJsonObject { put("tag", fallback); put("protocol", protocol) }
            return JsonPrimitive(fallback)
        }
        val block = output("blackhole", "idrug-full-block")
        val direct = output("freedom", "idrug-full-direct")
        val prefix = mutableListOf<JsonElement>(buildJsonObject {
            put("type", "field"); put("inboundTag", JsonArray(listOf(JsonPrimitive(HEALTH))))
            put(targetKey, target)
        })
        if (options.dnsHijackEnabled) {
            outbounds += buildJsonObject { put("tag", DNS); put("protocol", "dns") }
            prefix += buildJsonObject { put("type", "field"); put("port", "53"); put("outboundTag", DNS)
                put("inboundTag", JsonArray(listOf(JsonPrimitive(INBOUND)))) }
        }
        if (options.blockQuicEnabled) prefix += buildJsonObject {
            put("type", "field"); put("network", "udp"); put("port", "443"); put("outboundTag", block)
        }
        if (!options.ipv6Enabled) prefix += buildJsonObject {
            put("type", "field"); put("ip", JsonArray(listOf(JsonPrimitive("::/0")))); put("outboundTag", block)
        }
        val builder = XrayConfigurationBuilder()
        builder.explicitUserRules(descriptor).forEach { rule ->
            val value = rule.jsonObject.toMutableMap()
            when (value.remove("outboundTag")?.jsonPrimitive?.content) {
                "proxy" -> value[targetKey] = target
                "direct" -> value["outboundTag"] = direct
                "block" -> value["outboundTag"] = block
                else -> error("Неизвестное действие правила")
            }
            prefix += JsonObject(value)
        }
        // Full JSON profiles (such as "🇪🇺 🧠 Лучший для вас") already contain their complete
        // Smart routing table inside routing.rules (service-pinned outbounds, ru-proxy, ru-direct,
        // and balancer fallback). Execute the JSON profile's own rules directly without building
        // a duplicate route table on top.
        val rules = prefix + routing.getValue("rules").jsonArray
        fun inbound(listenPort: Int, tag: String) = buildJsonObject {
            put("tag", tag); put("protocol", "socks"); put("listen", "127.0.0.1"); put("port", listenPort)
            putJsonObject("settings") {
                put("auth", "password"); put("udp", tag != HEALTH)
                putJsonArray("accounts") { add(buildJsonObject {
                    put("user", credentials.username); put("pass", credentials.password)
                }) }
            }
            putJsonObject("sniffing") { put("enabled", tag != HEALTH); put("routeOnly", true)
                putJsonArray("destOverride") {
                    add("fakedns")
                    if (options.trafficSniffingEnabled) for (kind in listOf("http", "tls", "quic")) add(kind)
                } }
        }
        root.remove("remarks"); root.remove("meta")
        root["log"] = buildJsonObject { put("loglevel", "none"); put("access", "none"); put("error", "none") }
        root["inbounds"] = JsonArray(listOf(inbound(port, INBOUND), inbound(healthPort, HEALTH)))
        root["outbounds"] = JsonArray(outbounds)
        root["fakeDns"] = persistentFakeDnsPools()
        root["routing"] = JsonObject(routing + ("rules" to JsonArray(rules)))
        if (profile.automatic) root["stats"] = JsonObject(emptyMap())
        return JsonObject(root).toString()
    }
}
