package pw.idrug.connections.engine.mihomo

import java.util.Base64
import kotlinx.serialization.json.*
import pw.idrug.connections.engine.data.model.*
import pw.idrug.connections.engine.xray.LocalProxyCredentials
import pw.idrug.connections.engine.xray.XrayConfigurationOptions

/** Compiles the same versioned routing descriptor consumed by Xray; never executes subscriptions as YAML. */
internal class MihomoConfigurationBuilder(
    private val resources: (String?) -> JsonObject? = { null }
) {
    fun proxy(c: ProxyConfiguration): JsonObject {
        require(c.fullProfile == null) { "Полный профиль нельзя свести к одному серверу" }
        require(c.chain.isNullOrEmpty()) { "Цепочки пока доступны только через Xray" }
        if (c.outboundProtocol == OutboundProtocol.AMNEZIA_WG) return awg(c)
        return buildJsonObject {
            put("name", PROXY); put("server", c.resolvedIP ?: c.serverAddress)
            put("port", c.serverPort.toInt()); put("udp", true)
            when (c.outboundProtocol) {
                OutboundProtocol.VLESS -> {
                    put("type", "vless"); put("uuid", c.uuid.toString())
                    c.flow?.takeIf(String::isNotBlank)?.let { put("flow", it) }
                    if (c.encryption != "none") put("encryption", c.encryption)
                    put("packet-encoding", "xudp")
                }
                OutboundProtocol.TROJAN -> { put("type", "trojan"); put("password", requireNotNull(c.trojanPassword)) }
                OutboundProtocol.SHADOWSOCKS -> {
                    put("type", "ss"); put("cipher", requireNotNull(c.ssMethod)); put("password", requireNotNull(c.ssPassword))
                }
                OutboundProtocol.SOCKS5 -> {
                    put("type", "socks5")
                    c.socks5Username?.let { put("username", it); put("password", c.socks5Password.orEmpty()) }
                }
                else -> error("Этот протокол пока доступен только через Xray")
            }
            val tls = c.trojanTls ?: c.tls
            if (tls != null || c.reality != null) {
                put("tls", true)
                put(if (c.outboundProtocol == OutboundProtocol.TROJAN) "sni" else "servername",
                    c.reality?.serverName ?: requireNotNull(tls).serverName)
                put("skip-cert-verify", tls?.allowInsecure ?: false)
                // Named version aliases use Mihomo's corresponding browser family.
                val fp = c.reality?.fingerprint ?: requireNotNull(tls).fingerprint
                put("client-fingerprint", fingerprint(fp))
                tls?.alpn?.let { put("alpn", JsonArray(it.map(::JsonPrimitive))) }
                require(tls?.minVersion == null && tls?.maxVersion == null) {
                    "Ограничения версии TLS пока доступны только через Xray"
                }
                c.reality?.let { r -> putJsonObject("reality-opts") {
                    put("public-key", Base64.getUrlEncoder().withoutPadding().encodeToString(r.publicKey))
                    put("short-id", r.shortId.joinToString("") { "%02x".format(it.toInt() and 255) })
                    put("support-x25519mlkem768", true)
                } }
            }
            when (c.transport) {
                "tcp" -> Unit
                "ws" -> {
                    val ws = requireNotNull(c.websocket); put("network", "ws")
                    putJsonObject("ws-opts") {
                        put("path", ws.path)
                        put("headers", JsonObject((ws.headers + ("Host" to ws.host)).mapValues { JsonPrimitive(it.value) }))
                        put("max-early-data", ws.maxEarlyData)
                        put("early-data-header-name", ws.earlyDataHeaderName)
                    }
                }
                "httpupgrade" -> {
                    val upgrade = requireNotNull(c.httpUpgrade); put("network", "ws")
                    putJsonObject("ws-opts") {
                        put("path", upgrade.path); put("v2ray-http-upgrade", true)
                        put("headers", JsonObject((upgrade.headers + ("Host" to upgrade.host)).mapValues { JsonPrimitive(it.value) }))
                    }
                }
                "grpc" -> { put("network", "grpc"); putJsonObject("grpc-opts") {
                    val grpc = requireNotNull(c.grpc)
                    require(grpc.authority.isBlank() || grpc.authority == (c.reality?.serverName ?: c.tls?.serverName ?: c.serverAddress)) {
                        "Отдельный gRPC authority требует Xray"
                    }
                    put("grpc-service-name", grpc.serviceName)
                    if (grpc.userAgent.isNotBlank()) put("grpc-user-agent", grpc.userAgent)
                    if (grpc.healthCheckTimeout > 0) put("ping-interval", grpc.healthCheckTimeout)
                } }
                "xhttp", "splithttp" -> {
                    require(c.outboundProtocol == OutboundProtocol.VLESS) { "XHTTP этого протокола требует Xray" }
                    val x = requireNotNull(c.xhttp); put("network", "xhttp")
                    require(x.downloadSettingsJson.isBlank()) { "Раздельный XHTTP downlink пока доступен только через Xray" }
                    val names = mapOf("sessionIDPlacement" to "session-placement", "sessionIDKey" to "session-key", "sessionIDTable" to "session-table",
                        "sessionIDLength" to "session-length", "xmux" to "reuse-settings")
                    val extra = Json.parseToJsonElement(x.toExtraJson().ifBlank { "{}" }).jsonObject
                    val ignoredServerOptions = setOf("noSSEHeader", "scStreamUpServerSecs", "scMaxBufferedPosts", "serverMaxHeaderBytes")
                    putJsonObject("xhttp-opts") {
                        put("host", x.host); put("path", x.path); put("mode", x.mode.raw)
                        // Xray pools HTTP connections even with an empty XMUX config.
                        // Mihomo disables pooling when reuse-settings is absent.
                        put("reuse-settings", JsonObject(emptyMap()))
                        if (x.headers.isNotEmpty()) put("headers", JsonObject(x.headers.mapValues { JsonPrimitive(it.value) }))
                        extra.forEach { (key, value) ->
                            if (key !in ignoredServerOptions) {
                                val target = names[key] ?: kebab(key)
                                put(target, if (value is JsonObject) dashObject(value) else value)
                            }
                        }
                    }
                }
                else -> error("Транспорт ${c.transport} пока доступен только через Xray")
            }
        }
    }

    fun build(c: ProxyConfiguration?, options: XrayConfigurationOptions, port: Int, healthPort: Int,
        descriptor: String?, credentials: LocalProxyCredentials): String {
        c?.fullProfile?.let { full ->
            return MihomoFullProfileCompiler.build(full, resources(full.resourcesId), options, port, healthPort, credentials, descriptor)
        }
        val rules = mutableListOf<String>()
        val root = descriptor?.let { Json.parseToJsonElement(it).jsonObject }
        if (c != null && !options.globalProxy) require(root?.get("proxyCurrent") is JsonObject) {
            "Правила Smart недоступны. Обновите правила или включите всё через VPN"
        }
        if (healthPort > 0) rules += "IN-PORT,$healthPort,$PROXY"
        if (options.dnsHijackEnabled) rules += "DST-PORT,53,idrug-dns"
        if (options.blockQuicEnabled) rules += "AND,((NETWORK,UDP),(DST-PORT,443)),REJECT"
        if (!options.ipv6Enabled) rules += "IP-CIDR6,::/0,REJECT,no-resolve"
        root?.get("adBlock")?.jsonObject?.let { compact(it, "REJECT", rules) }
        root?.get("rules")?.jsonArray?.forEach { item ->
            val r = item.jsonObject
            val target = when (r["action"]?.jsonPrimitive?.content) {
                "direct" -> "DIRECT"; "reject" -> "REJECT"; "proxy_current" -> PROXY
                else -> error("Неизвестное действие правила")
            }
            for (key in listOf("domainRules", "ipRules")) r[key]?.jsonArray?.forEach { condition(it.jsonObject, target, rules) }
        }
        if (options.ipv6Enabled) rules += "IP-CIDR6,::/0,$PROXY,no-resolve"
        if (!options.globalProxy) {
            root?.get("proxyCurrent")?.jsonObject?.let { compact(it, PROXY, rules) }
            root?.get("bypassRules")?.jsonArray?.forEach { condition(it.jsonObject, "DIRECT", rules) }
        }
        rules += "MATCH,${if (c == null) "REJECT" else if (options.globalProxy) PROXY else "DIRECT"}"
        return buildJsonObject {
            put("mode", "rule"); put("log-level", if (options.diagnosticLoggingEnabled) "debug" else "silent")
            put("allow-lan", false); put("bind-address", "127.0.0.1")
            put("ipv6", options.ipv6Enabled); put("find-process-mode", "off"); put("geo-auto-update", false)
            put("authentication", JsonArray(listOf(JsonPrimitive("${credentials.username}:${credentials.password}"))))
            put("socks-port", port)
            if (healthPort > 0) putJsonArray("listeners") { add(buildJsonObject {
                put("name", "idrug-health"); put("type", "mixed"); put("listen", "127.0.0.1")
                put("port", healthPort); put("udp", false)
                putJsonArray("users") { add(buildJsonObject { put("username", credentials.username); put("password", credentials.password) }) }
            }) }
            putJsonArray("proxies") {
                if (c != null) add(proxy(c))
                add(buildJsonObject { put("name", "idrug-dns"); put("type", "dns") })
            }
            put("rules", JsonArray(rules.map(::JsonPrimitive)))
            putJsonObject("profile") { put("store-selected", false); put("store-fake-ip", true) }
            putJsonObject("dns") {
                put("enable", true); put("ipv6", options.ipv6Enabled)
                put("enhanced-mode", if (options.dnsHijackEnabled) "fake-ip" else "redir-host")
                put("fake-ip-range", "198.18.0.1/16")
                val dns = when(options.dnsProvider) { "google" -> "8.8.8.8"; "adguard" -> "94.140.14.14"; else -> "1.1.1.1" }
                put("default-nameserver", JsonArray(listOf(JsonPrimitive(dns))))
                put("proxy-server-nameserver", JsonArray(listOf(JsonPrimitive("https://$dns/dns-query"))))
                put("nameserver", JsonArray(listOf(JsonPrimitive("https://$dns/dns-query${if (c != null) "#$PROXY" else ""}"))))
                put("direct-nameserver", JsonArray(listOf(JsonPrimitive("https://$dns/dns-query"))))
            }
            putJsonObject("sniffer") {
                put("enable", options.trafficSniffingEnabled); put("parse-pure-ip", true)
                put("override-destination", false); put("force-dns-mapping", true)
                putJsonObject("sniff") { for (protocol in listOf("HTTP", "TLS", "QUIC")) putJsonObject(protocol) {
                    put("ports", JsonArray(listOf(JsonPrimitive(if (protocol == "HTTP") "80" else "443"))))
                } }
            }
        }.toString()
    }

    private fun compact(c: JsonObject, target: String, out: MutableList<String>) {
        for ((key, type) in mapOf("domainSuffixes" to "DOMAIN-SUFFIX", "domainKeywords" to "DOMAIN-KEYWORD",
            "ipv4Cidrs" to "IP-CIDR", "ipv6Cidrs" to "IP-CIDR6"))
            c[key]?.jsonArray?.forEach { out += rule(type, it.jsonPrimitive.content, target) }
    }
    private fun condition(c: JsonObject, target: String, out: MutableList<String>) {
        val type = when (c["type"]?.jsonPrimitive?.content) {
            "0", "ipCIDR" -> "IP-CIDR"; "1", "ipCIDR6" -> "IP-CIDR6"
            "2", "domain", "domainSuffix" -> "DOMAIN-SUFFIX"; "3", "domainKeyword" -> "DOMAIN-KEYWORD"
            else -> error("Неподдерживаемый тип правила")
        }
        out += rule(type, requireNotNull(c["value"]).jsonPrimitive.content, target)
    }
    private fun rule(type: String, value: String, target: String): String {
        require(value.isNotBlank() && ',' !in value && '\n' !in value && '\r' !in value)
        return "$type,$value,$target${if (type.startsWith("IP-")) ",no-resolve" else ""}"
    }
    private fun kebab(s: String) = s.replace(Regex("([A-Z]+)([A-Z][a-z])"), "$1-$2")
        .replace(Regex("([a-z0-9])([A-Z])"), "$1-$2").lowercase()
    private fun dashObject(o: JsonObject): JsonObject = JsonObject(o.map { (k,v) -> kebab(k) to if (v is JsonObject) dashObject(v) else v }.toMap())
    private fun fingerprint(f: TlsFingerprint): String = when(f) {
        TlsFingerprint.FIREFOX_148 -> "firefox148"; TlsFingerprint.SAFARI_26 -> "safari26"
        TlsFingerprint.CHROME_120 -> "chrome120"; TlsFingerprint.FIREFOX_120 -> "firefox120"
        TlsFingerprint.SAFARI_16 -> "safari16"; else -> f.raw.substringBefore('_')
    }

    private fun awg(c: ProxyConfiguration): JsonObject {
        val raw = AmneziaWgConfigSupport.normalizeForEngine(requireNotNull(c.amneziaWgConfig))
        AmneziaWgConfigSupport.parseForEngine(raw) // Same format/validation as the existing AWG core.
        val interfaceFields = linkedMapOf<String,String>()
        val peers = mutableListOf<MutableMap<String,String>>()
        var section: MutableMap<String,String>? = null
        raw.lineSequence().forEach { line ->
            val text = line.substringBefore('#').trim()
            when {
                text.equals("[Interface]", true) -> section = interfaceFields
                text.equals("[Peer]", true) -> section = linkedMapOf<String,String>().also(peers::add)
                '=' in text -> { val (key,value) = text.split('=', limit=2); section?.set(key.trim().lowercase(),value.trim()) }
            }
        }
        require(peers.isNotEmpty()) { "В AWG нет сервера" }
        return buildJsonObject {
            put("name", PROXY); put("type", "wireguard"); put("udp", true)
            put("private-key", requireNotNull(interfaceFields["privatekey"]))
            val addresses = requireNotNull(interfaceFields["address"]).split(',').map { it.trim().substringBefore('/') }
            addresses.firstOrNull { ':' !in it }?.let { put("ip", it) }
            addresses.firstOrNull { ':' in it }?.let { put("ipv6", it) }
            put("mtu", interfaceFields["mtu"]?.toIntOrNull() ?: 1280)
            putJsonArray("peers") { peers.forEach { p -> add(buildJsonObject {
                val endpoint = requireNotNull(p["endpoint"])
                put("server", endpoint.substringBeforeLast(':').trim('[',']')); put("port", endpoint.substringAfterLast(':').toInt())
                put("public-key", requireNotNull(p["publickey"]))
                p["presharedkey"]?.let { put("pre-shared-key", it) }
                put("allowed-ips", JsonArray(requireNotNull(p["allowedips"]).split(',').map { JsonPrimitive(it.trim()) }))
            }) } }
            val keyNames = mapOf("headerprotectionkey" to "header-protection-key", "contentpaddingaddition" to "content-padding-addition",
                "rekeyaftertime" to "rekey-after-time", "rekeytimeout" to "rekey-timeout", "rejectaftertime" to "reject-after-time",
                "keepalivetimeout" to "keepalive-timeout", "maxhandshakeattempts" to "max-handshake-attempts",
                "randomtrailers" to "random-trailers", "disablecookies" to "disable-cookies", "jmin" to "jmin", "jmax" to "jmax")
            putJsonObject("amnezia-wg-option") {
                put("version", if ("headerprotectionkey" in interfaceFields) 3 else 2)
                for ((key,value) in interfaceFields) {
                    if (key in keyNames || key.matches(Regex("[hijs][1-5]|jc|itime"))) {
                        val name = keyNames[key] ?: key
                        put(name, value.toIntOrNull()?.let(::JsonPrimitive) ?: when(value.lowercase()) {
                            "true", "false" -> JsonPrimitive(value.toBoolean()); else -> JsonPrimitive(value)
                        })
                    }
                }
            }
            put("persistent-keepalive", peers.maxOf { it["persistentkeepalive"]?.toIntOrNull() ?: 25 })
        }
    }
    companion object { const val PROXY = "idrug-proxy" }
}
