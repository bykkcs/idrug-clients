package pw.idrug.connections.engine.mihomo

import java.net.URLEncoder
import kotlinx.serialization.json.*
import pw.idrug.connections.engine.data.model.*
import pw.idrug.connections.engine.xray.*

/** Explicit supported Xray policy subset. Unsupported semantics fail before replacing the core. */
internal object MihomoFullProfileCompiler {
    fun proxy(outbound: JsonObject): JsonObject {
        require(outbound.getValue("protocol").jsonPrimitive.content == "vless")
        val entries = outbound.getValue("settings").jsonObject.getValue("vnext").jsonArray
        require(entries.size == 1)
        val entry = entries.single().jsonObject
        val users = entry.getValue("users").jsonArray
        require(users.size == 1)
        val user = users.single().jsonObject
        val stream = outbound.getValue("streamSettings").jsonObject
        val network = stream["network"]?.jsonPrimitive?.content ?: "tcp"
        require(network in setOf("tcp", "raw", "xhttp", "splithttp")) { "Этот полный профиль требует Xray" }
        val params = linkedMapOf("type" to if (network == "raw") "tcp" else network,
            "encryption" to (user["encryption"]?.jsonPrimitive?.content ?: "none"))
        user["flow"]?.jsonPrimitive?.content?.let { params["flow"] = it }
        val security = stream.getValue("security").jsonPrimitive.content
        params["security"] = security
        require(security in setOf("reality", "tls"))
        val tls = stream.getValue(if (security == "reality") "realitySettings" else "tlsSettings").jsonObject
        require(tls.keys.all { it in setOf("serverName", "publicKey", "shortId", "fingerprint", "alpn", "allowInsecure") }) {
            "Параметры TLS этого профиля требуют Xray"
        }
        mapOf("serverName" to "sni", "publicKey" to "pbk", "shortId" to "sid", "fingerprint" to "fp",
            "allowInsecure" to "allowInsecure").forEach { (key, dest) ->
            tls[key]?.jsonPrimitive?.content?.let { params[dest] = it }
        }
        (tls["alpn"] as? JsonArray)?.let { params["alpn"] = it.joinToString(",") { v -> v.jsonPrimitive.content } }
        if (network in setOf("xhttp", "splithttp")) {
            val x = (stream["xhttpSettings"] ?: stream["splithttpSettings"])?.jsonObject ?: JsonObject(emptyMap())
            for (key in listOf("path", "host", "mode")) x[key]?.jsonPrimitive?.content?.let { params[key] = it }
            params["extra"] = JsonObject(x - setOf("path", "host", "mode")).toString()
            require(x["downloadSettings"] == null) { "Раздельный XHTTP downlink требует Xray" }
        }
        require(outbound["mux"] == null || outbound["mux"]?.jsonObject?.get("enabled")?.jsonPrimitive?.booleanOrNull != true) {
            "MUX полной конфигурации требует Xray"
        }
        val address = entry.getValue("address").jsonPrimitive.content
        val host = if (':' in address) "[$address]" else address
        fun encode(s: String) = URLEncoder.encode(s, "UTF-8").replace("+", "%20")
        val link = "vless://${user.getValue("id").jsonPrimitive.content}@$host:${entry.getValue("port").jsonPrimitive.content}?" +
            params.entries.joinToString("&") { (k, v) -> "$k=${encode(v)}" }
        val proxy = MihomoConfigurationBuilder().proxy(ProxyConfiguration.fromUrl(link))
        return JsonObject(proxy + ("name" to outbound.getValue("tag")))
    }

    fun build(profile: FullProxyProfile, resources: JsonObject?, options: XrayConfigurationOptions,
        port: Int, healthPort: Int, credentials: LocalProxyCredentials, descriptor: String?): String {
        val source = Json.parseToJsonElement(FullProfileCompiler.build(profile, resources, options,
            port, healthPort, credentials, descriptor)).jsonObject
        require(source["burstObservatory"] == null) { "Burst Observatory требует Xray" }
        val outbounds = source.getValue("outbounds").jsonArray.map { it.jsonObject }
        val names = outbounds.associate { o -> o.getValue("tag").jsonPrimitive.content to when(o.getValue("protocol").jsonPrimitive.content) {
            "freedom" -> "DIRECT"; "blackhole" -> "REJECT"; "dns" -> "idrug-dns"
            "vless" -> o.getValue("tag").jsonPrimitive.content
            else -> error("Неподдерживаемый выход")
        } }
        val proxies = outbounds.filter { it["protocol"]?.jsonPrimitive?.content == "vless" }.map(::proxy)
        require(proxies.none { it["name"]?.jsonPrimitive?.content in setOf("DIRECT", "REJECT", "idrug-dns") })
        val routing = source.getValue("routing").jsonObject
        val observer = source["observatory"] as? JsonObject
        val groups = (routing["balancers"] as? JsonArray).orEmpty().map { item ->
            val b = item.jsonObject
            require(b["strategy"]?.jsonObject?.get("type")?.jsonPrimitive?.content == "leastPing")
            val selectors = b.getValue("selector").jsonArray.map { it.jsonPrimitive.content }
            val members = proxies.map { it.getValue("name").jsonPrimitive.content }
                .filter { name -> selectors.any(name::startsWith) }
            require(members.isNotEmpty() && observer != null)
            val fallback = b["fallbackTag"]?.jsonPrimitive?.content
            val ordered = if (fallback == null) members else listOf(fallback) + members.filterNot { it == fallback }
            require(ordered.all { it in members })
            val interval = observer.getValue("probeInterval").jsonPrimitive.content
            require(interval.matches(Regex("[0-9]+s")))
            val seconds = interval.removeSuffix("s").toInt()
            require(seconds in 10..3600)
            buildJsonObject {
                put("name", b.getValue("tag")); put("type", "url-test")
                put("proxies", JsonArray(ordered.map(::JsonPrimitive)))
                put("url", observer.getValue("probeURL")); put("interval", seconds)
                put("timeout", 5000); put("tolerance", 50); put("lazy", false)
            }
        }
        val providers = linkedMapOf<String, JsonElement>()
        fun provider(behavior: String, payload: List<String>): String {
            val data = JsonArray(payload.distinct().map(::JsonPrimitive))
            val name = "idrug-" + behavior + "-" + pw.idrug.connections.engine.data.network.FullProfileResources
                .digest(data.toString().toByteArray()).take(24)
            providers.putIfAbsent(name, buildJsonObject {
                put("type", "inline"); put("behavior", behavior); put("payload", data)
            })
            return name
        }
        fun domainProviders(values: List<String>): List<String> {
            val regular = values.filter { it.startsWith("domain:") || it.startsWith("full:") }
            val special = values - regular.toSet()
            return buildList {
                if (regular.isNotEmpty()) add(provider("domain", regular.map {
                    if (it.startsWith("domain:")) "+." + it.removePrefix("domain:") else it.removePrefix("full:")
                }))
                if (special.isNotEmpty()) add(provider("classical", special.map(::domainRule)))
            }
        }
        val rules = mutableListOf<String>()
        source.getValue("routing").jsonObject.getValue("rules").jsonArray.forEach { item ->
            val rule = item.jsonObject
            require(rule.keys.all { it in setOf("type", "domain", "ip", "network", "port", "outboundTag", "balancerTag", "ruleTag", "inboundTag") }) {
                "Правило полной конфигурации требует Xray"
            }
            val target = rule["balancerTag"]?.jsonPrimitive?.content ?: names[rule["outboundTag"]?.jsonPrimitive?.content]
                ?: error("Неизвестный выход правила")
            if (rule["inboundTag"] != null) {
                when (rule["inboundTag"]?.jsonArray?.single()?.jsonPrimitive?.content) {
                    FullProfileCompiler.HEALTH -> rules += "IN-PORT,$healthPort,$target"
                    FullProfileCompiler.INBOUND -> {
                        require(rule["port"]?.jsonPrimitive?.content == "53" && target == "idrug-dns")
                        rules += "AND,((IN-PORT,$port),(DST-PORT,53)),idrug-dns"
                    }
                    else -> error("Неподдерживаемый вход правила")
                }
            } else {
                val common = mutableListOf<String>()
                rule["port"]?.jsonPrimitive?.content?.let { common += "DST-PORT,${it.replace(',', '/')}" }
                rule["network"]?.jsonPrimitive?.content?.let { n ->
                    require(n in setOf("tcp", "udp", "tcp,udp"))
                    if (n != "tcp,udp") common += "NETWORK,${n.uppercase()}"
                }
                val domains = domainProviders((rule["domain"] as? JsonArray).orEmpty().map { it.jsonPrimitive.content })
                    .map { "RULE-SET,$it" }
                val addresses = (rule["ip"] as? JsonArray).orEmpty().map { it.jsonPrimitive.content }
                val ips = if (addresses.isEmpty()) emptyList() else listOf("RULE-SET," + provider("ipcidr", addresses))
                require(domains.isEmpty() || ips.isEmpty()) { "Совместные доменные/IP правила требуют Xray" }
                val alternatives = (domains + ips).ifEmpty { listOf("") }
                alternatives.forEach { condition ->
                    val terms = common + listOf(condition).filter(String::isNotBlank)
                    rules += when (terms.size) {
                        0 -> "MATCH,$target"
                        1 -> "${terms.single()},$target${if (ips.isNotEmpty()) ",no-resolve" else ""}"
                        else -> "AND,(${terms.joinToString(",") { "($it${if (it in ips) ",no-resolve" else ""})" }}),$target"
                    }
                }
            }
        }
        // Xray's unmatched default is its first outbound, never DIRECT.
        rules += "MATCH,${names.getValue(outbounds.first().getValue("tag").jsonPrimitive.content)}"
        val dns = source.getValue("dns").jsonObject
        require(dns.keys.all { it in setOf("servers", "queryStrategy") }) { "Параметры DNS этого профиля требуют Xray" }
        require(dns["queryStrategy"]?.jsonPrimitive?.content in setOf(null, "UseIP", "UseIPv4")) {
            "Стратегия DNS этого профиля требует Xray"
        }
        val servers = dns.getValue("servers").jsonArray
        val policy = linkedMapOf<String, JsonElement>()
        val fallbackDns = mutableListOf<JsonElement>()
        servers.forEach { value ->
            val server = value as? JsonObject
            val address = dnsServerAddress(value)
            val domains = (server?.get("domains") as? JsonArray).orEmpty()
            domainProviders(domains.map { it.jsonPrimitive.content }).forEach { name ->
                policy.putIfAbsent("rule-set:$name", JsonArray(listOf(JsonPrimitive(address))))
            }
            if (server?.get("skipFallback")?.jsonPrimitive?.booleanOrNull != true) fallbackDns += JsonPrimitive(address)
        }
        require(fallbackDns.isNotEmpty())
        return buildJsonObject {
            put("mode", "rule"); put("log-level", if (options.diagnosticLoggingEnabled) "debug" else "silent"); put("allow-lan", false); put("bind-address", "127.0.0.1")
            put("ipv6", options.ipv6Enabled); put("find-process-mode", "off"); put("geo-auto-update", false)
            put("socks-port", port); put("authentication", JsonArray(listOf(JsonPrimitive("${credentials.username}:${credentials.password}"))))
            putJsonArray("listeners") { add(buildJsonObject {
                put("name", FullProfileCompiler.HEALTH); put("type", "mixed"); put("listen", "127.0.0.1"); put("port", healthPort)
                put("udp", false); putJsonArray("users") { add(buildJsonObject { put("username", credentials.username); put("password", credentials.password) }) }
            }) }
            put("proxies", JsonArray(proxies + buildJsonObject { put("name", "idrug-dns"); put("type", "dns") }))
            put("proxy-groups", JsonArray(groups)); put("rules", JsonArray(rules.map(::JsonPrimitive)))
            put("rule-providers", JsonObject(providers))
            putJsonObject("dns") {
                put("enable", true); put("ipv6", options.ipv6Enabled && source.getValue("dns").jsonObject["queryStrategy"]?.jsonPrimitive?.content != "UseIPv4")
                put("enhanced-mode", "redir-host"); put("respect-rules", true)
                put("default-nameserver", JsonArray(listOf(JsonPrimitive("77.88.8.8"))))
                put("proxy-server-nameserver", JsonArray(listOf(JsonPrimitive("77.88.8.8"))))
                put("nameserver", JsonArray(fallbackDns.distinct())); put("nameserver-policy", JsonObject(policy))
            }
            putJsonObject("sniffer") {
                put("enable", options.trafficSniffingEnabled); put("parse-pure-ip", true); put("override-destination", false); put("force-dns-mapping", true)
                putJsonObject("sniff") { for (p in listOf("HTTP", "TLS", "QUIC")) putJsonObject(p) {
                    put("ports", JsonArray(listOf(JsonPrimitive(if (p == "HTTP") "80" else "443"))))
                } }
            }
        }.toString()
    }

    internal fun dnsServerAddress(value: JsonElement): String {
        val server = value as? JsonObject
        require(server == null || server.keys.all { it in setOf("address", "port", "domains", "skipFallback") }) {
            "Параметры DNS-сервера этого профиля требуют Xray"
        }
        val address = server?.get("address")?.jsonPrimitive?.content ?: value.jsonPrimitive.content
        val port = server?.get("port")?.let { requireNotNull(it.jsonPrimitive.intOrNull) { "Некорректный порт DNS" } }
        require(port == null || port in 0..65535)
        require(address.startsWith("https://") || address.matches(Regex("[0-9.]+"))) { "DNS этого профиля требует Xray" }
        if (address.startsWith("https://")) {
            require(port == null || port == 0) { "Порт HTTPS DNS должен быть указан в URL" }
            return address
        }
        return if (port == null || port == 0 || port == 53) address else "udp://$address:$port"
    }

    private fun domainRule(value: String): String = when {
        value.startsWith("domain:") -> "DOMAIN-SUFFIX,${value.removePrefix("domain:")}"
        value.startsWith("full:") -> "DOMAIN,${value.removePrefix("full:")}"
        value.startsWith("regexp:") -> "DOMAIN-REGEX,${value.removePrefix("regexp:")}"
        value.startsWith("keyword:") -> "DOMAIN-KEYWORD,${value.removePrefix("keyword:")}"
        else -> "DOMAIN-KEYWORD,$value"
    }
}
