package pw.idrug.connections.engine.mihomo

import java.util.UUID
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test
import pw.idrug.connections.engine.data.model.*
import pw.idrug.connections.engine.xray.*

class MihomoConfigurationBuilderTest {
    private val builder = MihomoConfigurationBuilder()
    private val config = ProxyConfiguration(name = "test", serverAddress = "vpn.example", serverPort = 443u,
        uuid = UUID.fromString("11111111-1111-4111-8111-111111111111"), encryption = "none",
        security = "tls", tls = TlsConfiguration("vpn.example"))
    private val options = XrayConfigurationOptions(tunFd = -1, mtu = 1400, ipv6Enabled = false,
        dnsHijackEnabled = true, trafficSniffingEnabled = true, blockQuicEnabled = true,
        globalProxy = true, muxEnabled = false, xudpEnabled = false, muxCompatible = false)
    private val credentials = LocalProxyCredentials.create()
    @Test fun keepsTlsValidationAndEndpoint() {
        val proxy = builder.proxy(config)
        assertEquals("vpn.example", proxy["servername"]!!.jsonPrimitive.content)
        assertFalse(proxy["skip-cert-verify"]!!.jsonPrimitive.boolean)
        assertEquals("vless", proxy["type"]!!.jsonPrimitive.content)
    }
    @Test fun usesTrojanSniEvenWhenEndpointIsResolvedIp() {
        val p=builder.proxy(config.copy(outboundProtocol=OutboundProtocol.TROJAN,trojanPassword="test",
            trojanTls=config.tls,resolvedIP="192.0.2.10"))
        assertEquals("vpn.example",p["sni"]!!.jsonPrimitive.content)
        assertEquals("192.0.2.10",p["server"]!!.jsonPrimitive.content)
        assertFalse(p["skip-cert-verify"]!!.jsonPrimitive.boolean)
    }
    @Test fun convertsXhttpMethodAndQueryWithoutLosingAcronyms() {
        val p = builder.proxy(config.copy(transport = "xhttp", xhttp = XHttpConfiguration(
            host = "cdn.example", mode = XHttpMode.PACKET_UP, uplinkHTTPMethod = "GET",
            sessionPlacement = XHttpPlacement.QUERY, seqPlacement = XHttpPlacement.QUERY,
            sessionKey = "sid", noGrpcHeader = true, xPaddingObfsMode = true,
            xmuxJson = "{\"maxConcurrency\":\"4\"}")))
        val x = p["xhttp-opts"]!!.jsonObject
        assertEquals("GET", x["uplink-http-method"]!!.jsonPrimitive.content)
        assertEquals("query", x["session-placement"]!!.jsonPrimitive.content)
        assertEquals("sid", x["session-key"]!!.jsonPrimitive.content)
        assertTrue(x["no-grpc-header"]!!.jsonPrimitive.boolean)
        assertEquals("4", x["reuse-settings"]!!.jsonObject["max-concurrency"]!!.jsonPrimitive.content)
    }
    @Test fun healthPrecedesSmartDirectFallback() {
        val raw = builder.build(config, options.copy(globalProxy = false), 20001, 20002,
            "{\"schemaVersion\":1,\"proxyCurrent\":{\"domainSuffixes\":[\"telegram.org\"]}}", credentials)
        val root = Json.parseToJsonElement(raw).jsonObject
        val rules = root["rules"]!!.jsonArray.map { it.jsonPrimitive.content }
        assertEquals("IN-PORT,20002,idrug-proxy", rules.first())
        assertTrue("DOMAIN-SUFFIX,telegram.org,idrug-proxy" in rules)
        assertEquals("MATCH,DIRECT", rules.last())
        assertEquals("mixed", root["listeners"]!!.jsonArray.first().jsonObject["type"]!!.jsonPrimitive.content)
    }
    @Test(expected = IllegalArgumentException::class) fun refusesSmartWithoutRules() {
        builder.build(config, options.copy(globalProxy = false), 20001, 20002, null, credentials)
    }
    @Test(expected = IllegalStateException::class) fun refusesUnsupportedTransportInsteadOfTcpFallback() {
        builder.proxy(config.copy(transport = "unsupported"))
    }
    @Test fun keepsBlockingAndUserRulePriorityInGlobalMode() {
        val raw = builder.build(config, options, 20001, 20002,
            "{\"adBlock\":{\"domainSuffixes\":[\"ads.example\"]},\"rules\":[{\"action\":\"direct\",\"domainRules\":[{\"type\":\"domainSuffix\",\"value\":\"local.example\"}]}]}", credentials)
        val rules = Json.parseToJsonElement(raw).jsonObject["rules"]!!.jsonArray.map { it.jsonPrimitive.content }
        assertTrue(rules.indexOf("DOMAIN-SUFFIX,ads.example,REJECT") < rules.indexOf("DOMAIN-SUFFIX,local.example,DIRECT"))
        assertEquals("MATCH,idrug-proxy", rules.last())
    }
    @Test fun disablesControllerAndLanExposure() {
        val r = Json.parseToJsonElement(builder.build(config, options, 20001, 20002, null, credentials)).jsonObject
        assertFalse(r["allow-lan"]!!.jsonPrimitive.boolean)
        assertEquals("127.0.0.1",r["bind-address"]!!.jsonPrimitive.content)
        assertNull(r["external-controller"])
        assertTrue(r["authentication"]!!.jsonArray.isNotEmpty())
    }
    @Test(expected = IllegalArgumentException::class) fun rejectsRuleInjection() {
        builder.build(config,options,20001,20002,
            "{\"rules\":[{\"action\":\"direct\",\"domainRules\":[{\"type\":\"domainSuffix\",\"value\":\"example.com,REJECT\"}]}]}",credentials)
    }
    @Test fun retainsWebSocketHeadersAndEarlyDataHeader() {
        val p = builder.proxy(config.copy(transport = "ws", websocket = WebSocketConfiguration(
            "front.example", "/ws", mapOf("X-Test" to "value"), 2048, "X-Early-Data")))
        val ws = p["ws-opts"]!!.jsonObject
        assertEquals("value", ws["headers"]!!.jsonObject["X-Test"]!!.jsonPrimitive.content)
        assertEquals("front.example", ws["headers"]!!.jsonObject["Host"]!!.jsonPrimitive.content)
        assertEquals("X-Early-Data", ws["early-data-header-name"]!!.jsonPrimitive.content)
        assertEquals(2048, ws["max-early-data"]!!.jsonPrimitive.int)
    }
    @Test fun enablesXhttpReuseWithoutInventingTimeouts() {
        val p = builder.proxy(config.copy(transport = "xhttp", xhttp = XHttpConfiguration("vpn.example")))
        assertEquals(JsonObject(emptyMap()), p["xhttp-opts"]!!.jsonObject["reuse-settings"])
    }
    @Test fun retainsRealityKeyAndVisionFlow() {
        val p = builder.proxy(config.copy(tls = null, security = "reality", flow = "xtls-rprx-vision",
            reality = RealityConfiguration("front.example", ByteArray(32) { it.toByte() }, byteArrayOf(0, -1))))
        assertEquals("front.example", p["servername"]!!.jsonPrimitive.content)
        assertEquals("00ff", p["reality-opts"]!!.jsonObject["short-id"]!!.jsonPrimitive.content)
        assertEquals("xtls-rprx-vision", p["flow"]!!.jsonPrimitive.content)
        assertFalse(p["skip-cert-verify"]!!.jsonPrimitive.boolean)
        assertEquals("firefox148",p["client-fingerprint"]!!.jsonPrimitive.content)
        assertTrue(p["reality-opts"]!!.jsonObject["support-x25519mlkem768"]!!.jsonPrimitive.boolean)
    }
    @Test fun supportsHttpUpgradeWithoutPretendingItIsWebsocket() {
        val ws = builder.proxy(config.copy(transport = "httpupgrade",
            httpUpgrade = HttpUpgradeConfiguration("front.example", "/upgrade", mapOf("X-Test" to "one"))))["ws-opts"]!!.jsonObject
        assertTrue(ws["v2ray-http-upgrade"]!!.jsonPrimitive.boolean)
        assertEquals("one", ws["headers"]!!.jsonObject["X-Test"]!!.jsonPrimitive.content)
    }
    @Test fun diagnosticsAreOffUnlessRequested() {
        fun level(o: XrayConfigurationOptions) = Json.parseToJsonElement(builder.build(config,o,20001,20002,null,credentials))
            .jsonObject["log-level"]!!.jsonPrimitive.content
        assertEquals("silent", level(options))
        assertEquals("debug", level(options.copy(diagnosticLoggingEnabled = true)))
    }
    @Test fun normalizesAmnezia31KeysAndFlags() {
        val p = builder.proxy(AmneziaWgConfigSupport.fromConfig(awg("""
            HeaderProtectionKey = 0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20
            ContentPaddingAddition = 10-100
            RandomTrailers = on
            DisableCookies = off
        """.trimIndent())))
        val a = p["amnezia-wg-option"]!!.jsonObject
        assertEquals(3, a["version"]!!.jsonPrimitive.int)
        assertTrue(a["random-trailers"]!!.jsonPrimitive.boolean)
        assertFalse(a["disable-cookies"]!!.jsonPrimitive.boolean)
        assertEquals("AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=", a["header-protection-key"]!!.jsonPrimitive.content)
        assertEquals("10-100", a["content-padding-addition"]!!.jsonPrimitive.content)
    }
    @Test fun preservesExplicitAmneziaKeepaliveDisable() {
        val p = builder.proxy(AmneziaWgConfigSupport.fromConfig(awg().replace("PersistentKeepalive = 25", "PersistentKeepalive = 0")))
        assertEquals(0,p["persistent-keepalive"]!!.jsonPrimitive.int)
    }
    @Test fun ipv6AndQuicRulesFollowSettings() {
        val r = Json.parseToJsonElement(builder.build(config,options.copy(ipv6Enabled=true,blockQuicEnabled=false),20001,20002,null,credentials)).jsonObject
        val rules = r["rules"]!!.jsonArray.map { it.jsonPrimitive.content }
        assertTrue("IP-CIDR6,::/0,idrug-proxy,no-resolve" in rules)
        assertFalse(rules.any { it.contains("NETWORK,UDP") })
        assertTrue(r["ipv6"]!!.jsonPrimitive.boolean)
    }
    @Test(expected = IllegalArgumentException::class) fun refusesTrojanXhttpRatherThanDroppingTransport() {
        builder.proxy(config.copy(outboundProtocol=OutboundProtocol.TROJAN,trojanPassword="test",trojanTls=config.tls,
            transport="xhttp",xhttp=XHttpConfiguration("front.example")))
    }
    @Test fun emitsOptionalCrossLanguageFixtures() {
        val directory = System.getenv("IDRUG_MIHOMO_FIXTURES")?.let(java.nio.file.Paths::get) ?: return
        java.nio.file.Files.createDirectories(directory)
        val cases = linkedMapOf("tcp-tls" to config,
            "reality-vision" to config.copy(tls=null,security="reality",flow="xtls-rprx-vision",
                reality=RealityConfiguration("front.example",ByteArray(32){(it+1).toByte()},byteArrayOf(1,2))),
            "ws" to config.copy(transport="ws",websocket=WebSocketConfiguration("front.example","/ws")),
            "httpupgrade" to config.copy(transport="httpupgrade",httpUpgrade=HttpUpgradeConfiguration("front.example","/upgrade")),
            "grpc" to config.copy(transport="grpc",grpc=pw.idrug.connections.engine.protocol.grpc.GrpcConfiguration(serviceName="idrug")),
            "trojan" to config.copy(outboundProtocol=OutboundProtocol.TROJAN,trojanPassword="test",trojanTls=config.tls),
            "ss" to config.copy(outboundProtocol=OutboundProtocol.SHADOWSOCKS,tls=null,security="none",ssMethod="aes-128-gcm",ssPassword="test"),
            "socks5" to config.copy(outboundProtocol=OutboundProtocol.SOCKS5,tls=null,security="none",socks5Username="test",socks5Password="secret"),
            "awg2" to AmneziaWgConfigSupport.fromConfig(awg()),
            "awg3" to AmneziaWgConfigSupport.fromConfig(awg("HeaderProtectionKey = AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=\nRandomTrailers = true\nDisableCookies = true")))
        XHttpMode.entries.forEach { mode -> cases["xhttp-${mode.raw}"] = config.copy(transport="xhttp",xhttp=XHttpConfiguration("front.example",mode=mode)) }
        cases["xhttp-query-get"] = config.copy(transport="xhttp",xhttp=XHttpConfiguration("front.example",mode=XHttpMode.PACKET_UP,
            uplinkHTTPMethod="GET",sessionPlacement=XHttpPlacement.QUERY,seqPlacement=XHttpPlacement.QUERY,xPaddingObfsMode=true,
            scMaxEachPostBytesFrom=400000,scMaxEachPostBytes=800000,xmuxJson="{\"maxConcurrency\":\"4\",\"hMaxReusableSecs\":\"60-90\"}"))
        cases.forEach { (name,c) ->
            java.nio.file.Files.writeString(directory.resolve("$name.json"),builder.build(c,options,20001,20002,null,credentials))
        }
    }
    @Test fun sniffingUsesRoutingOnlyAndChecksSharedDnsMappings() {
        val raw = Json.parseToJsonElement(builder.build(config,options,20001,20002,null,credentials)).jsonObject
        val sniff = raw.getValue("sniffer").jsonObject
        assertEquals(JsonPrimitive(false), sniff["override-destination"])
        assertEquals(JsonPrimitive(true), sniff["force-dns-mapping"])
    }
    @Test fun emitsRoutingRegressionFixtures() {
        val dir = System.getenv("IDRUG_ROUTING_FIXTURES")?.let { java.io.File(it) } ?: return
        dir.mkdirs()
        java.io.File(dir,"normal-sniff.json").writeText(builder.build(config,options,20001,20002,null,credentials))
        val full = FullProxyProfile.fromJson(Json.parseToJsonElement(javaClass.getResource("/full-profile/profiles.json")!!.readText())
            .jsonArray.last().jsonObject).fullProfile!!
        java.io.File(dir,"full-sniff.json").writeText(MihomoFullProfileCompiler.build(full,null,options,20001,20002,credentials,null))
    }
    private fun awg(extra: String = "") = """
        [Interface]
        Address = 10.66.66.2/32
        PrivateKey = AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=
        Jc = 5
        Jmin = 10
        Jmax = 50
        S1 = 76
        S2 = 47
        S3 = 76
        S4 = 47
        H1 = 1
        H2 = 2
        H3 = 3
        H4 = 4
        $extra
        [Peer]
        PublicKey = ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=
        AllowedIPs = 0.0.0.0/0, ::/0
        Endpoint = 192.0.2.10:443
        PersistentKeepalive = 25
    """.trimIndent()
}
