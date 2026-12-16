package pw.idrug.connections.engine.xray

import kotlinx.serialization.json.*
import pw.idrug.connections.engine.data.model.FullProxyProfile

/** Preserves the provider's routing program while Android owns every local listener. */
internal object FullProfileCompiler {
    const val INBOUND = "idrug-full-in"
    const val HEALTH = "idrug-full-health"
    const val DNS = "idrug-full-dns"
    private const val MAX_EXPANDED_RULE_ENTRIES = 250_000
    private const val MIN_PROBE_INTERVAL_SECONDS = 180L
    private const val MAX_BURST_SAMPLING = 3
    private val expandCacheLock = Any()
    private var cachedExpandKey: Pair<JsonObject, Int>? = null
    private var cachedExpandedResult: JsonObject? = null

    private val durationPart = Regex("""([0-9]+(?:\.[0-9]*)?|\.[0-9]+)(ns|us|µs|μs|ms|s|m|h)""")
    private val nanosPerUnit = mapOf(
        "ns" to 1L, "us" to 1_000L, "µs" to 1_000L, "μs" to 1_000L,
        "ms" to 1_000_000L, "s" to 1_000_000_000L,
        "m" to 60_000_000_000L, "h" to 3_600_000_000_000L
    )

    private fun clampGoDurationSeconds(raw: String?, minSeconds: Long): String {
        val text = raw?.trim().orEmpty()
        val minimum = "${minSeconds}s"
        var offset = if (text.startsWith('+')) 1 else 0
        var totalNanos = 0L
        while (offset < text.length) {
            val part = durationPart.matchAt(text, offset) ?: return minimum
            val (number, unit) = part.destructured
            val nanos = (number.toBigDecimal() * nanosPerUnit.getValue(unit).toBigDecimal())
                .setScale(0, java.math.RoundingMode.DOWN)
            if (nanos > (Long.MAX_VALUE - totalNanos).toBigDecimal()) return minimum
            totalNanos += nanos.toLong()
            offset = part.range.last + 1
        }
        return if (totalNanos >= minSeconds * 1_000_000_000L) text else minimum
    }

    /** Fallback geo-resources when a full JSON profile is imported standalone without an idrug-full-profiles envelope. */
    val defaultStandaloneResources: JsonObject by lazy {
        val stream = checkNotNull(FullProfileCompiler::class.java.getResourceAsStream("/idrug/incy-routing.json.gz"))
        java.util.zip.GZIPInputStream(stream).bufferedReader(Charsets.UTF_8).use {
            Json.parseToJsonElement(it.readText()).jsonObject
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
        require(groupTags.size == balancers.size) { "Повторяющееся имя группы автовыбора" }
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
        for (pool in listOf("198.18.0.0/15")) add(buildJsonObject {
            put("ipPool", pool); put("poolSize", 65_535)
        })
    }

    fun expand(profile: FullProxyProfile, resources: JsonObject?): JsonObject {
        val cacheKey = profile.xray to System.identityHashCode(resources)
        synchronized(expandCacheLock) {
            if (cachedExpandKey == cacheKey) {
                cachedExpandedResult?.let { return it }
            }
        }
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
            stream?.get("sockopt")?.let { options ->
                require(options is JsonObject && options.keys.all { it == "domainStrategy" }) {
                    "Привязкой сокетов управляет приложение"
                }
            }
        }
        fun expandList(values: JsonArray, kind: String): JsonArray = JsonArray(buildList {
            values.forEach { value ->
                val text = value.jsonPrimitive.content
                val prefix = if (kind == "domain") "geosite:" else "geoip:"
                if (text.startsWith(prefix)) {
                    val code = text.removePrefix(prefix)
                    val tables = resources ?: defaultStandaloneResources
                    val rows = (tables[kind] as? JsonObject)?.get(code) as? JsonArray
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
        )).also { result ->
            synchronized(expandCacheLock) {
                cachedExpandKey = cacheKey
                cachedExpandedResult = result
            }
        }
    }

    fun build(profile: FullProxyProfile, resources: JsonObject?, options: XrayConfigurationOptions,
        port: Int, healthPort: Int, credentials: LocalProxyCredentials, descriptor: String?): String {
        require(port in 1..65535 && healthPort in 1..65535 && port != healthPort)
        val expanded = validate(profile, resources)
        val root = expanded.toMutableMap()
        val outbounds = expanded.getValue("outbounds").jsonArray.toMutableList()
        val routing = expanded.getValue("routing").jsonObject
        if (!options.ipv6Enabled) {
            outbounds.map { it.jsonObject }.filter { it["protocol"] == JsonPrimitive("vless") }.forEach { out ->
                require(out.getValue("settings").jsonObject.getValue("vnext").jsonArray.none {
                    ':' in it.jsonObject.getValue("address").jsonPrimitive.content
                }) { "В профиле указан IPv6-адрес сервера" }
            }
        }
        val first = outbounds.first().jsonObject
        require(first["protocol"]?.jsonPrimitive?.content == "vless") { "Первый выход должен быть прокси" }
        val defaultGroup = routing.getValue("rules").jsonArray.map { it.jsonObject }.firstOrNull {
            it.keys.all { key -> key in setOf("type", "network", "balancerTag", "outboundTag", "ruleTag") } &&
                it["network"]?.jsonPrimitive?.content in setOf("tcp,udp", "udp,tcp")
        }?.get("balancerTag")
        val targetKey = if (defaultGroup == null) "outboundTag" else "balancerTag"
        val target = defaultGroup ?: first.getValue("tag")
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
        val builder = XrayConfigurationBuilder()
        builder.explicitUserRules(descriptor, options.applyDownloadedSmartRules).forEach { rule ->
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
        val combinedRules = (if (options.applyDownloadedSmartRules) prefix else prefix + routing.getValue("rules").jsonArray).toMutableList()
        if (!options.ipv6Enabled) {
            // Place literal-IPv6 block after domain-only rules (before the first IP rule or final
            // catch-all) so IPOnDemand does not trigger synchronous DoH lookups on domain matches.
            val ipv6Block = buildJsonObject {
                put("type", "field"); put("ip", JsonArray(listOf(JsonPrimitive("::/0")))); put("outboundTag", block)
            }
            val insertAt = combinedRules.indexOfFirst { el ->
                val obj = el.jsonObject
                "ip" in obj || ("domain" !in obj && "inboundTag" !in obj && "port" !in obj)
            }.let { if (it >= 0) it else combinedRules.size }
            combinedRules.add(insertAt, ipv6Block)
        }
        val rules = combinedRules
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
        if (!options.ipv6Enabled) {
            val dns = root.getValue("dns").jsonObject
            val servers = dns.getValue("servers").jsonArray.map { server ->
                if (server is JsonObject) JsonObject(server + ("queryStrategy" to JsonPrimitive("UseIPv4"))) else server
            }
            root["dns"] = JsonObject(dns + mapOf("queryStrategy" to JsonPrimitive("UseIPv4"), "servers" to JsonArray(servers)))
        }
        (root["observatory"] as? JsonObject)?.let { obs ->
            val prevInterval = (obs["probeInterval"] as? JsonPrimitive)?.contentOrNull
            root["observatory"] = JsonObject(obs + mapOf(
                "enableConcurrency" to JsonPrimitive(false),
                "probeInterval" to JsonPrimitive(clampGoDurationSeconds(prevInterval, MIN_PROBE_INTERVAL_SECONDS))
            ))
        }
        (root["burstObservatory"] as? JsonObject)?.let { burst ->
            val ping = (burst["pingConfig"] as? JsonObject).orEmpty()
            val prevInterval = (ping["interval"] as? JsonPrimitive)?.contentOrNull
            val prevSampling = (ping["sampling"] as? JsonPrimitive)?.intOrNull ?: MAX_BURST_SAMPLING
            root["burstObservatory"] = JsonObject(burst + (
                "pingConfig" to JsonObject(ping + mapOf(
                    "interval" to JsonPrimitive(clampGoDurationSeconds(prevInterval, MIN_PROBE_INTERVAL_SECONDS)),
                    "sampling" to JsonPrimitive(prevSampling.coerceIn(1, MAX_BURST_SAMPLING))
                ))
            ))
        }
        root.remove("stats")
        root["fakeDns"] = persistentFakeDnsPools()
        root["routing"] = JsonObject(routing + ("rules" to JsonArray(rules)))
        return JsonObject(root).toString()
    }
}
