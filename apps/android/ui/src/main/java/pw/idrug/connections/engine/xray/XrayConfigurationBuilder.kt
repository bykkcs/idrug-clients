package pw.idrug.connections.engine.xray

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

internal data class XrayConfigurationOptions(
    val tunFd: Int,
    val mtu: Int,
    val ipv6Enabled: Boolean,
    val dnsHijackEnabled: Boolean,
    val trafficSniffingEnabled: Boolean,
    val blockQuicEnabled: Boolean,
    val globalProxy: Boolean,
    val muxEnabled: Boolean,
    val xudpEnabled: Boolean,
    val muxCompatible: Boolean,
    val dnsProvider: String = "cloudflare",
    val diagnosticLoggingEnabled: Boolean = false,
    val applyDownloadedSmartRules: Boolean = false
)

private data class RoutingRulesKey(
    val globalProxy: Boolean,
    val dnsHijackEnabled: Boolean,
    val blockQuicEnabled: Boolean,
    val ipv6Enabled: Boolean
)

private data class RoutingDescriptorSnapshot(
    val root: JsonObject?,
    val hasProxyCurrent: Boolean
)

/** Assembles a complete Xray config around one validated proxy outbound. */
internal class XrayConfigurationBuilder(
    private val json: Json = Json { ignoreUnknownKeys = true }
) {
    private val defaultCredentials by lazy { LocalProxyCredentials.create() }
    internal fun explicitUserRules(descriptor: String?, includeSmart: Boolean = false): List<JsonElement> = buildList {
        val root = descriptor?.let { json.parseToJsonElement(it).jsonObject }
        if (includeSmart) require(root?.get("proxyCurrent") is JsonObject) { "Правила Smart ещё не загружены" }
        if (root == null) return@buildList
        root["adBlock"]?.asObjectOrNull()?.let { addCompactRules(it, BLOCK_TAG, this) }
        addUserRules(root["rules"]?.asArrayOrNull(), this)
        if (includeSmart) {
            root["proxyCurrent"]?.asObjectOrNull()?.let { addCompactRules(it, PROXY_TAG, this) }
            addBypassRules(root["bypassRules"]?.asArrayOrNull(), this)
            add(fieldRule(DIRECT_TAG, network = "tcp,udp"))
        }
    }
    /** The native probe forces this exact outbound; no direct/fallback route. */
    fun buildProbe(proxyOutbound: JsonObject, options: XrayConfigurationOptions): String =
        JsonObject(mapOf("outbounds" to JsonArray(listOf(
            sanitizeProxyOutbound(proxyOutbound, options)
        )))).toString()

    /** Builds the HEV -> loopback SOCKS -> Xray production datapath. */
    fun buildLocalSocks(
        proxyOutbound: JsonObject,
        options: XrayConfigurationOptions,
        listenPort: Int,
        routingDescriptor: String?,
        healthPort: Int = 0,
        credentials: LocalProxyCredentials = defaultCredentials
    ): String {
        require(listenPort in 1..65_535) { "Invalid local SOCKS port" }
        val outbound = sanitizeProxyOutbound(proxyOutbound, options)
        val routingSnapshot = parseRoutingDescriptorCached(routingDescriptor)
        if (!options.globalProxy) {
            require(routingSnapshot.hasProxyCurrent) {
                "Smart Routing rules are unavailable. Refresh the rules or use Everything through VPN."
            }
        }

        val outbounds = mutableListOf<JsonElement>(
            outbound,
            outbound("freedom", DIRECT_TAG, jsonObject("targetStrategy" to "AsIs")),
            outbound("blackhole", BLOCK_TAG, JsonObject(emptyMap()))
        )
        if (options.dnsHijackEnabled) {
            outbounds += dnsOutbound(options)
        }

        val root = linkedMapOf<String, JsonElement>()
        root["log"] = jsonObject("access" to "none", "error" to "none", "loglevel" to "none")
        root["inbounds"] = JsonArray(buildList {
            add(socksInbound(options, listenPort, credentials))
            if (healthPort != 0) {
                require(healthPort in 1..65_535 && healthPort != listenPort)
                add(JsonObject(socksInbound(options, healthPort, credentials, udp = false) + ("tag" to JsonPrimitive(HEALTH_TAG))))
            }
        })
        root["outbounds"] = JsonArray(outbounds)
        val routingRulesJson = buildRoutingRulesJsonCached(
            options,
            routingDescriptor,
            routingSnapshot.root
        )
        root["dns"] = dnsConfiguration(options)
        // Keep reverse lookup available for previously issued addresses, even
        // when this generation stops issuing synthetic/IPv6 DNS answers.
        root["fakeDns"] = stableFakeDnsPools()
        return serializeConfiguration(root, routingRulesJson)
    }

    fun build(
        proxyOutbound: JsonObject,
        options: XrayConfigurationOptions,
        routingDescriptor: String?
    ): String {
        val outbound = sanitizeProxyOutbound(proxyOutbound, options)
        val routingSnapshot = parseRoutingDescriptorCached(routingDescriptor)
        if (!options.globalProxy) {
            require(routingSnapshot.hasProxyCurrent) {
                "Smart Routing rules are unavailable. Refresh the rules or use Everything through VPN."
            }
        }

        val outbounds = mutableListOf<JsonElement>(
            outbound,
            outbound("freedom", DIRECT_TAG, jsonObject("targetStrategy" to "AsIs")),
            outbound("blackhole", BLOCK_TAG, JsonObject(emptyMap()))
        )
        if (options.dnsHijackEnabled) {
            outbounds += dnsOutbound(options)
        }

        val root = linkedMapOf<String, JsonElement>()
        root["env"] = jsonObject("xray.tun.fd" to options.tunFd.toString())
        root["log"] = jsonObject(
            "access" to "none",
            "error" to "none",
            "loglevel" to "none"
        )
        root["inbounds"] = JsonArray(listOf(tunInbound(options)))
        root["outbounds"] = JsonArray(outbounds)
        val routingRulesJson = buildRoutingRulesJsonCached(
            options,
            routingDescriptor,
            routingSnapshot.root
        )
        root["dns"] = dnsConfiguration(options)
        root["fakeDns"] = stableFakeDnsPools()
        return serializeConfiguration(root, routingRulesJson)
    }

    private fun dnsConfiguration(options: XrayConfigurationOptions): JsonObject = JsonObject(
        mapOf(
            // Routing lookups explicitly disable FakeDNS in the pinned core.
            // They skip the first entry and resolve real addresses over the proxy.
            "servers" to JsonArray(buildList {
                if (options.dnsHijackEnabled) add(JsonPrimitive("fakedns"))
                XrayDnsPolicy.forProvider(options.dnsProvider).dohServers.forEach { server ->
                    add(JsonObject(mapOf(
                        "address" to JsonPrimitive(server),
                        "timeoutMs" to JsonPrimitive(2_000)
                    )))
                }
            }),
            "tag" to JsonPrimitive(DNS_LOOKUP_TAG),
            "queryStrategy" to JsonPrimitive(if (options.ipv6Enabled) "UseIP" else "UseIPv4")
        )
    )

    private fun dnsOutbound(options: XrayConfigurationOptions): JsonObject = JsonObject(
        outbound("dns", DNS_TAG, JsonObject(mapOf(
            "rewriteNetwork" to JsonPrimitive("tcp"),
            "rewriteAddress" to JsonPrimitive(XrayDnsPolicy.forProvider(options.dnsProvider).tcpHost),
            "rewritePort" to JsonPrimitive(53),
            "rules" to JsonArray(listOf(
                jsonObject("action" to "hijack", "qType" to if (options.ipv6Enabled) "1,28" else "1"),
                // HTTPS/SVCB address hints bypass FakeDNS. NOERROR/NODATA makes
                // clients use their A/AAAA answers without waiting for a timeout.
                JsonObject(mapOf(
                    "action" to JsonPrimitive("return"),
                    "qType" to JsonPrimitive(if (options.ipv6Enabled) "64,65" else "28,64,65"),
                    "rCode" to JsonPrimitive(0)
                )),
                jsonObject("action" to "direct")
            ))
        ))).toMutableMap().apply {
            // "direct" here means forward unchanged DNS bytes, not physical
            // network access. TXT/SRV/etc travel over the selected proxy via TCP.
            put("streamSettings", JsonObject(mapOf(
                "sockopt" to jsonObject("dialerProxy" to PROXY_TAG)
            )))
        }
    )

    private fun sanitizeProxyOutbound(
        source: JsonObject,
        options: XrayConfigurationOptions
    ): JsonObject {
        val result = source.toMutableMap()
        // libXray uses sendThrough as temporary display-name metadata while
        // converting share links. It is not a bind address in the runtime config.
        result.remove("sendThrough")
        result["tag"] = JsonPrimitive(PROXY_TAG)

        // libXray's share-link converter serializes the complete REALITYConfig
        // Go struct, including server-only fields such as `serverNames`,
        // `privateKey` and `shortIds`. Feeding that object back to Xray makes a
        // client outbound look like a server config and startup fails with
        // `empty "serverNames"`. An outbound must contain only the client half
        // of REALITYConfig. Keep this normalization here so every transport
        // (TCP, XHTTP, gRPC, WebSocket) gets the same valid runtime shape.
        val streamSettings = result["streamSettings"] as? JsonObject
        val normalizedStreamSettings = streamSettings?.toMutableMap() ?: linkedMapOf()
        val realitySettings = streamSettings?.get("realitySettings") as? JsonObject
        if (realitySettings != null) {
            normalizedStreamSettings["realitySettings"] = JsonObject(
                realitySettings.filterKeys(REALITY_CLIENT_FIELDS::contains)
            )
        }

        if (normalizedStreamSettings.isNotEmpty()) {
            result["streamSettings"] = JsonObject(normalizedStreamSettings)
        }

        if (options.muxEnabled && options.muxCompatible) {
            result["mux"] = JsonObject(
                mapOf(
                    "enabled" to JsonPrimitive(true),
                    "concurrency" to JsonPrimitive(8),
                    "xudpConcurrency" to JsonPrimitive(if (options.xudpEnabled) 8 else -1),
                    "xudpProxyUDP443" to JsonPrimitive(
                        if (options.blockQuicEnabled) "reject" else "allow"
                    )
                )
            )
        } else {
            result.remove("mux")
        }
        return XraySocketPolicy.apply(JsonObject(result))
    }

    private fun tunInbound(options: XrayConfigurationOptions): JsonObject {
        val overrides = buildList {
            add(JsonPrimitive("fakedns"))
            if (options.trafficSniffingEnabled) {
                add(JsonPrimitive("http"))
                add(JsonPrimitive("tls"))
                add(JsonPrimitive("quic"))
            }
        }
        val fields = linkedMapOf<String, JsonElement>(
            "tag" to JsonPrimitive(TUN_TAG),
            "protocol" to JsonPrimitive("tun"),
            "settings" to JsonObject(mapOf("mtu" to JsonPrimitive(options.mtu)))
        )
        if (overrides.isNotEmpty()) {
            fields["sniffing"] = JsonObject(
                mapOf(
                    "enabled" to JsonPrimitive(true),
                    "destOverride" to JsonArray(overrides),
                    "routeOnly" to JsonPrimitive(true)
                )
            )
        }
        return JsonObject(fields)
    }

    private fun socksInbound(
        options: XrayConfigurationOptions, listenPort: Int,
        credentials: LocalProxyCredentials, udp: Boolean = true
    ): JsonObject {
        val overrides = buildList {
            add(JsonPrimitive("fakedns"))
            if (options.trafficSniffingEnabled) {
                add(JsonPrimitive("http"))
                add(JsonPrimitive("tls"))
                add(JsonPrimitive("quic"))
            }
        }
        val fields = linkedMapOf<String, JsonElement>(
            "tag" to JsonPrimitive(SOCKS_TAG),
            "listen" to JsonPrimitive("127.0.0.1"),
            "port" to JsonPrimitive(listenPort),
            "protocol" to JsonPrimitive("socks"),
            "settings" to JsonObject(
                mapOf(
                    "auth" to JsonPrimitive("password"),
                    "accounts" to JsonArray(listOf(jsonObject(
                        "user" to credentials.username, "pass" to credentials.password
                    ))),
                    "udp" to JsonPrimitive(udp)
                )
            )
        )
        if (overrides.isNotEmpty()) {
            fields["sniffing"] = JsonObject(
                mapOf(
                    "enabled" to JsonPrimitive(true),
                    "destOverride" to JsonArray(overrides),
                    "routeOnly" to JsonPrimitive(true)
                )
            )
        }
        return JsonObject(fields)
    }

    private fun buildRoutingRulesJsonCached(
        options: XrayConfigurationOptions,
        descriptorText: String?,
        root: JsonObject?
    ): String {
        val key = RoutingRulesKey(
            globalProxy = options.globalProxy,
            dnsHijackEnabled = options.dnsHijackEnabled,
            blockQuicEnabled = options.blockQuicEnabled,
            ipv6Enabled = options.ipv6Enabled
        )
        if (descriptorText == null) {
            return JsonArray(buildRoutingRules(options, root)).toString()
        }
        return synchronized(ROUTING_CACHE_LOCK) {
            // Another builder may have installed a different last entry after this builder
            // parsed descriptorText. Restore the already parsed immutable root without scanning
            // or reparsing the source string.
            if (cachedRoutingDescriptorText !== descriptorText) {
                cachedRoutingDescriptorText = descriptorText
                cachedRoutingDescriptorRoot = root
                cachedRoutingDescriptorHasProxyCurrent =
                    root?.get("proxyCurrent") is JsonObject
                cachedRoutingRulesKey = null
                cachedRoutingRules = null
            }
            cachedRoutingRules?.takeIf { cachedRoutingRulesKey == key }?.let { cached ->
                return@synchronized cached.serializedJson
            }
            val buildRoot = root ?: cachedRoutingDescriptorRoot ?: run {
                routingDescriptorParseCount++
                parseRoutingDescriptor(descriptorText).also { reparsed ->
                    cachedRoutingDescriptorRoot = reparsed
                    cachedRoutingDescriptorHasProxyCurrent =
                        reparsed?.get("proxyCurrent") is JsonObject
                }
            }
            val cached = CachedRoutingRules(
                serializedJson = JsonArray(buildRoutingRules(options, buildRoot)).toString()
            )
            cached.also {
                cachedRoutingRulesKey = key
                cachedRoutingRules = cached
                routingRulesBuildCount++
                routingRulesSerializationCount++
            }.serializedJson.also {
                // The serialized rules are sufficient for subsequent core
                // rebuilds with this key. Release the much larger parsed tree;
                // a rare settings-key change may reparse it on demand.
                cachedRoutingDescriptorRoot = null
            }
        }
    }

    private fun buildRoutingRules(
        options: XrayConfigurationOptions,
        root: JsonObject?
    ): List<JsonElement> = buildList {
        // Isolated loopback health inbound can never match DIRECT, ad blocking or user rules.
        add(JsonObject(mapOf(
            "type" to JsonPrimitive("field"),
            "inboundTag" to JsonArray(listOf(JsonPrimitive(HEALTH_TAG))),
            "outboundTag" to JsonPrimitive(PROXY_TAG)
        )))
        // DNS traffic must leave through the proxy before port/IP/domain rules
        // can match it; otherwise routing can recursively request its own DNS.
        add(JsonObject(mapOf(
            "type" to JsonPrimitive("field"),
            "inboundTag" to JsonArray(listOf(JsonPrimitive(DNS_LOOKUP_TAG))),
            "outboundTag" to JsonPrimitive(PROXY_TAG)
        )))
        if (options.dnsHijackEnabled) {
            add(fieldRule(DNS_TAG, port = "53", network = "tcp,udp"))
        }
        if (options.blockQuicEnabled) {
            add(fieldRule(BLOCK_TAG, port = "443", network = "udp"))
        }

        // Privacy blocking has the same absolute priority as DomainRouter,
        // including in Everything-through-VPN mode.
        root?.get("adBlock")?.asObjectOrNull()?.let { compact ->
            addCompactRules(compact, BLOCK_TAG, this)
        }

        // Explicit user rules are valid in both modes. In global mode the
        // unmatched default remains proxy; in Smart mode server rules follow.
        if (root != null) {
            addUserRules(root["rules"]?.asArrayOrNull(), this)
        }
        if (!options.globalProxy && root != null) {
            root["proxyCurrent"]?.asObjectOrNull()?.let { compact ->
                addCompactDomainRules(compact, PROXY_TAG, this)
            }
            addBypassDomainRules(root["bypassRules"]?.asArrayOrNull(), this)
        }
        // Place IPv6 catch-all after domain rules so IPOnDemand never triggers
        // synchronous DoH lookups for domains already matched by suffix/keyword.
        if (!options.ipv6Enabled) {
            add(fieldRule(BLOCK_TAG, ips = listOf("::/0")))
        } else {
            add(fieldRule(PROXY_TAG, ips = listOf("::/0")))
        }
        if (!options.globalProxy && root != null) {
            root["proxyCurrent"]?.asObjectOrNull()?.let { compact ->
                addCompactIpRules(compact, PROXY_TAG, this)
            }
            addBypassIpRules(root["bypassRules"]?.asArrayOrNull(), this)
        }

        add(fieldRule(if (options.globalProxy) PROXY_TAG else DIRECT_TAG, network = "tcp,udp"))
    }

    private fun addCompactRules(
        compact: JsonObject,
        outboundTag: String,
        output: MutableList<JsonElement>
    ) {
        addCompactDomainRules(compact, outboundTag, output)
        addCompactIpRules(compact, outboundTag, output)
    }

    private fun addCompactDomainRules(
        compact: JsonObject,
        outboundTag: String,
        output: MutableList<JsonElement>
    ) {
        val domains = buildList {
            compact.strings("domainSuffixes").forEach { add("domain:$it") }
            compact.strings("domainKeywords").forEach { add("keyword:$it") }
        }
        if (domains.isNotEmpty()) output += fieldRule(outboundTag, domains = domains)
    }

    private fun addCompactIpRules(
        compact: JsonObject,
        outboundTag: String,
        output: MutableList<JsonElement>
    ) {
        val ips = compact.strings("ipv4Cidrs") + compact.strings("ipv6Cidrs")
        if (ips.isNotEmpty()) output += fieldRule(outboundTag, ips = ips)
    }

    private fun addUserRules(rules: JsonArray?, output: MutableList<JsonElement>) {
        rules ?: return
        for (element in rules) {
            val rule = element.asObjectOrNull() ?: continue
            val tag = when (rule["action"]?.jsonPrimitive?.contentOrNull) {
                "direct" -> DIRECT_TAG
                "reject" -> BLOCK_TAG
                "proxy_current" -> PROXY_TAG
                else -> continue
            }
            val domains = mutableListOf<String>()
            val ips = mutableListOf<String>()
            rule["domainRules"]?.asArrayOrNull()?.forEach { condition ->
                condition.asObjectOrNull()?.appendCondition(domains, ips)
            }
            rule["ipRules"]?.asArrayOrNull()?.forEach { condition ->
                condition.asObjectOrNull()?.appendCondition(domains, ips)
            }
            if (domains.isNotEmpty()) output += fieldRule(tag, domains = domains)
            if (ips.isNotEmpty()) output += fieldRule(tag, ips = ips)
        }
    }

    private fun addBypassRules(rules: JsonArray?, output: MutableList<JsonElement>) {
        addBypassDomainRules(rules, output)
        addBypassIpRules(rules, output)
    }

    private fun addBypassDomainRules(rules: JsonArray?, output: MutableList<JsonElement>) {
        rules ?: return
        val domains = mutableListOf<String>()
        val ips = mutableListOf<String>()
        rules.forEach { element -> element.asObjectOrNull()?.appendCondition(domains, ips) }
        if (domains.isNotEmpty()) output += fieldRule(DIRECT_TAG, domains = domains)
    }

    private fun addBypassIpRules(rules: JsonArray?, output: MutableList<JsonElement>) {
        rules ?: return
        val domains = mutableListOf<String>()
        val ips = mutableListOf<String>()
        rules.forEach { element -> element.asObjectOrNull()?.appendCondition(domains, ips) }
        if (ips.isNotEmpty()) output += fieldRule(DIRECT_TAG, ips = ips)
    }

    private fun JsonObject.appendCondition(domains: MutableList<String>, ips: MutableList<String>) {
        val value = get("value")?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
        if (value.isEmpty()) return
        when (ruleType(get("type"))) {
            0, 1 -> ips += value
            2 -> domains += "domain:$value"
            3 -> domains += "keyword:$value"
        }
    }

    private fun ruleType(value: JsonElement?): Int? {
        val primitive = value as? JsonPrimitive ?: return null
        primitive.intOrNull?.let { return it }
        return when (primitive.contentOrNull) {
            "ipCIDR" -> 0
            "ipCIDR6" -> 1
            "domain", "domainSuffix" -> 2
            "domainKeyword" -> 3
            else -> null
        }
    }

    private fun fieldRule(
        outboundTag: String,
        domains: List<String> = emptyList(),
        ips: List<String> = emptyList(),
        port: String? = null,
        network: String? = null
    ): JsonObject {
        val fields = linkedMapOf<String, JsonElement>(
            "type" to JsonPrimitive("field"),
            "outboundTag" to JsonPrimitive(outboundTag)
        )
        if (domains.isNotEmpty()) fields["domain"] = domains.toJsonArray()
        if (ips.isNotEmpty()) fields["ip"] = ips.toJsonArray()
        if (port != null) fields["port"] = JsonPrimitive(port)
        if (network != null) fields["network"] = JsonPrimitive(network)
        return JsonObject(fields)
    }

    private fun parseRoutingDescriptor(raw: String): JsonObject? = runCatching {
        json.parseToJsonElement(raw).jsonObject
    }.getOrNull()

    private fun parseRoutingDescriptorCached(raw: String?): RoutingDescriptorSnapshot {
        if (raw == null) {
            synchronized(ROUTING_CACHE_LOCK) {
                cachedRoutingDescriptorText = null
                cachedRoutingDescriptorRoot = null
                cachedRoutingDescriptorHasProxyCurrent = false
                cachedRoutingRulesKey = null
                cachedRoutingRules = null
            }
            return RoutingDescriptorSnapshot(root = null, hasProxyCurrent = false)
        }
        // The VPN service deliberately reuses the same immutable String while
        // routing.json is unchanged. Identity comparison avoids both reparsing
        // the multi-megabyte rule set and an equally expensive content scan.
        return synchronized(ROUTING_CACHE_LOCK) {
            if (cachedRoutingDescriptorText === raw) {
                return@synchronized RoutingDescriptorSnapshot(
                    root = cachedRoutingDescriptorRoot,
                    hasProxyCurrent = cachedRoutingDescriptorHasProxyCurrent
                )
            }
            val root = parseRoutingDescriptor(raw)
            RoutingDescriptorSnapshot(
                root = root,
                hasProxyCurrent = root?.get("proxyCurrent") is JsonObject
            ).also { snapshot ->
                cachedRoutingDescriptorText = raw
                cachedRoutingDescriptorRoot = snapshot.root
                cachedRoutingDescriptorHasProxyCurrent = snapshot.hasProxyCurrent
                cachedRoutingRulesKey = null
                cachedRoutingRules = null
                routingDescriptorParseCount++
            }
        }
    }

    private fun JsonObject.strings(key: String): List<String> =
        get(key)?.asArrayOrNull().orEmpty().mapNotNull { element ->
            element.jsonPrimitive.contentOrNull?.trim()?.takeIf(String::isNotEmpty)
        }

    private fun JsonElement.asObjectOrNull(): JsonObject? = this as? JsonObject
    private fun JsonElement.asArrayOrNull(): JsonArray? = this as? JsonArray
    private fun List<String>.toJsonArray() = JsonArray(map(::JsonPrimitive))

    private fun outbound(protocol: String, tag: String, settings: JsonObject) = XraySocketPolicy.apply(JsonObject(
        mapOf(
            "protocol" to JsonPrimitive(protocol),
            "tag" to JsonPrimitive(tag),
            "settings" to settings
        )
    ))

    private fun fakeDnsPool(ipPool: String) = JsonObject(
        mapOf(
            "ipPool" to JsonPrimitive(ipPool),
            "poolSize" to JsonPrimitive(65_535)
        )
    )

    private fun stableFakeDnsPools() = JsonArray(
        listOf(fakeDnsPool("198.18.0.0/15"))
    )

    private fun jsonObject(vararg values: Pair<String, String>): JsonObject = JsonObject(
        values.associate { (key, value) -> key to JsonPrimitive(value) }
    )

    private fun serializeConfiguration(
        fields: Map<String, JsonElement>,
        routingRulesJson: String
    ): String {
        val routingJson = appendRawJsonObjectField(
            // IPIfNonMatch never resolves while our final catch-all rule exists.
            serializedObject = jsonObject("domainStrategy" to "IPOnDemand").toString(),
            fieldName = "rules",
            rawValue = routingRulesJson
        )
        return appendRawJsonObjectField(
            serializedObject = JsonObject(fields).toString(),
            fieldName = "routing",
            rawValue = routingJson
        )
    }

    private fun appendRawJsonObjectField(
        serializedObject: String,
        fieldName: String,
        rawValue: String
    ): String {
        check(serializedObject.length >= 2 && serializedObject.first() == '{' &&
            serializedObject.last() == '}') {
            "Expected a serialized JSON object"
        }
        return buildString(serializedObject.length + fieldName.length + rawValue.length + 5) {
            append(serializedObject, 0, serializedObject.lastIndex)
            if (serializedObject.length > 2) append(',')
            append(JsonPrimitive(fieldName).toString())
            append(':')
            append(rawValue)
            append('}')
        }
    }

    internal companion object {
        private data class CachedRoutingRules(
            val serializedJson: String
        )

        private val ROUTING_CACHE_LOCK = Any()
        private var cachedRoutingDescriptorText: String? = null
        private var cachedRoutingDescriptorRoot: JsonObject? = null
        private var cachedRoutingDescriptorHasProxyCurrent = false
        private var cachedRoutingRulesKey: RoutingRulesKey? = null
        private var cachedRoutingRules: CachedRoutingRules? = null
        private var routingDescriptorParseCount = 0
        private var routingRulesBuildCount = 0
        private var routingRulesSerializationCount = 0

        internal fun resetRoutingCacheForTests() = synchronized(ROUTING_CACHE_LOCK) {
            cachedRoutingDescriptorText = null
            cachedRoutingDescriptorRoot = null
            cachedRoutingDescriptorHasProxyCurrent = false
            cachedRoutingRulesKey = null
            cachedRoutingRules = null
            routingDescriptorParseCount = 0
            routingRulesBuildCount = 0
            routingRulesSerializationCount = 0
        }

        internal fun routingCacheStatsForTests(): Triple<Int, Int, Int> =
            synchronized(ROUTING_CACHE_LOCK) {
                Triple(
                    routingDescriptorParseCount,
                    routingRulesBuildCount,
                    routingRulesSerializationCount
                )
            }

        internal fun routingCacheRetainsParsedRootForTests(): Boolean =
            synchronized(ROUTING_CACHE_LOCK) { cachedRoutingDescriptorRoot != null }

        private val REALITY_CLIENT_FIELDS = setOf(
            "fingerprint",
            "serverName",
            "password",
            "publicKey",
            "shortId",
            "mldsa65Verify",
            "spiderX"
        )
        private const val TUN_TAG = "tun-in"
        private const val SOCKS_TAG = "socks-in"
        private const val HEALTH_TAG = "idrug-health"
        private const val PROXY_TAG = "proxy"
        private const val DIRECT_TAG = "direct"
        private const val BLOCK_TAG = "block"
        private const val DNS_TAG = "dns-out"
        private const val DNS_LOOKUP_TAG = "dns-lookup"
    }
}
