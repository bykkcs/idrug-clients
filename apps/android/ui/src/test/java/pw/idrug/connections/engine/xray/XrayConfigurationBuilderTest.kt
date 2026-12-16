package pw.idrug.connections.engine.xray

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class XrayConfigurationBuilderTest {
    private val json = Json { ignoreUnknownKeys = true }
    private val builder = XrayConfigurationBuilder(json)

    @Test
    fun `both loopback inbounds require per-core credentials and health disables UDP`() {
        val credentials = LocalProxyCredentials.create()
        val root = json.parseToJsonElement(builder.buildLocalSocks(
            proxyOutbound(), options(true), 28108, null, 28109, credentials
        )).jsonObject
        root.getValue("inbounds").jsonArray.forEachIndexed { index, value ->
            val settings = value.jsonObject.getValue("settings").jsonObject
            assertEquals("password", settings.getValue("auth").jsonPrimitive.content)
            val account = settings.getValue("accounts").jsonArray.single().jsonObject
            assertEquals(credentials.username, account.getValue("user").jsonPrimitive.content)
            assertEquals(credentials.password, account.getValue("pass").jsonPrimitive.content)
            assertEquals(index == 0, settings.getValue("udp").jsonPrimitive.boolean)
        }
        assertFalse(credentials.toString().contains(credentials.password))
        assertFalse(credentials.password == LocalProxyCredentials.create().password)
    }

    @Test
    fun `IPv6 disabled rejects literal IPv6 before smart direct fallback`() {
        for (global in listOf(true, false)) {
            val root = json.parseToJsonElement(builder.buildLocalSocks(
                proxyOutbound(), options(global).copy(ipv6Enabled = false), 28108, routingDescriptor
            )).jsonObject
            val rules = root.getValue("routing").jsonObject.getValue("rules").jsonArray
            val v6 = rules.first { it.jsonObject["ip"]?.jsonArray?.any { ip -> ip.jsonPrimitive.content == "::/0" } == true }.jsonObject
            assertEquals("block", v6.getValue("outboundTag").jsonPrimitive.content)
        }
    }

    @Test
    fun `health inbound is loopback only and forced to proxy before direct user rules`() {
        val rulesWithDirect = routingDescriptor.replace("\"rules\": []",
            "\"rules\": [{\"action\":\"direct\",\"domainRules\":[{\"type\":\"domainSuffix\",\"value\":\"gstatic.com\"}],\"ipRules\":[]}]")
        for (global in listOf(true, false)) {
            val root = json.parseToJsonElement(builder.buildLocalSocks(
                proxyOutbound(), options(global), 28108, rulesWithDirect, healthPort = 28109
            )).jsonObject
            val health = root.getValue("inbounds").jsonArray[1].jsonObject
            assertEquals("127.0.0.1", health.getValue("listen").jsonPrimitive.content)
            assertEquals("28109", health.getValue("port").jsonPrimitive.content)
            val first = root.getValue("routing").jsonObject.getValue("rules").jsonArray.first().jsonObject
            assertEquals(health.getValue("tag"), first.getValue("inboundTag").jsonArray.single())
            assertEquals("proxy", first.getValue("outboundTag").jsonPrimitive.content)
        }
    }

    @Test
    fun `android local socks config does not ask Xray to own the tun`() {
        val root = json.parseToJsonElement(
            builder.buildLocalSocks(proxyOutbound(), options(global = true), 28_108, null)
        ).jsonObject

        assertFalse("env" in root)
        val inbound = root["inbounds"]!!.jsonArray.single().jsonObject
        assertEquals("127.0.0.1", inbound["listen"]!!.jsonPrimitive.content)
        assertEquals("28108", inbound["port"]!!.jsonPrimitive.content)
        assertEquals("socks", inbound["protocol"]!!.jsonPrimitive.content)
        assertTrue(inbound["settings"]!!.jsonObject["udp"]!!.jsonPrimitive.boolean)
        assertEquals("proxy", root["routing"]!!.jsonObject["rules"]!!.jsonArray.last()
            .jsonObject["outboundTag"]!!.jsonPrimitive.content)
    }

    @Test
    fun `local socks strips server-only reality fields from client outbound`() {
        val convertedOutbound = json.parseToJsonElement(
            """
            {
              "protocol":"vless",
              "settings":{},
              "streamSettings":{
                "network":"tcp",
                "security":"reality",
                "realitySettings":{
                  "serverNames":null,
                  "privateKey":"",
                  "shortIds":null,
                  "target":null,
                  "fingerprint":"randomized",
                  "serverName":"edge.example",
                  "publicKey":"public-key",
                  "shortId":"0123456789abcdef",
                  "spiderX":"/"
                }
              }
            }
            """.trimIndent()
        ).jsonObject

        val root = json.parseToJsonElement(
            builder.buildLocalSocks(convertedOutbound, options(global = true), 28_108, null)
        ).jsonObject
        val reality = root["outbounds"]!!.jsonArray.first().jsonObject
            .getValue("streamSettings").jsonObject
            .getValue("realitySettings").jsonObject

        assertEquals("edge.example", reality["serverName"]!!.jsonPrimitive.content)
        assertEquals("randomized", reality["fingerprint"]!!.jsonPrimitive.content)
        assertFalse("serverNames" in reality)
        assertFalse("privateKey" in reality)
        assertFalse("shortIds" in reality)
        assertFalse("target" in reality)
    }

    @Test
    fun `vless outbound keeps idle mobile transports alive`() {
        val root = json.parseToJsonElement(
            builder.buildLocalSocks(proxyOutbound(), options(global = true), 28_108, null)
        ).jsonObject
        val sockopt = root["outbounds"]!!.jsonArray.first().jsonObject
            .getValue("streamSettings").jsonObject
            .getValue("sockopt").jsonObject

        assertEquals(120, sockopt["tcpKeepAliveIdle"]!!.jsonPrimitive.content.toInt())
        assertEquals(30, sockopt["tcpKeepAliveInterval"]!!.jsonPrimitive.content.toInt())
        assertEquals(20_000, sockopt["tcpUserTimeout"]!!.jsonPrimitive.content.toInt())
    }

    @Test
    fun `explicit server socket tuning is preserved`() {
        val outbound = json.parseToJsonElement(
            """{"protocol":"vless","settings":{},"streamSettings":{"sockopt":{"tcpUserTimeout":25000}}}"""
        ).jsonObject
        val root = json.parseToJsonElement(
            builder.buildLocalSocks(outbound, options(global = true), 28_108, null)
        ).jsonObject
        val sockopt = root["outbounds"]!!.jsonArray.first().jsonObject
            .getValue("streamSettings").jsonObject
            .getValue("sockopt").jsonObject

        assertEquals(25_000, sockopt["tcpUserTimeout"]!!.jsonPrimitive.content.toInt())
        assertEquals(120, sockopt["tcpKeepAliveIdle"]!!.jsonPrimitive.content.toInt())
    }

    @Test
    fun `global config owns tun fd and defaults traffic to proxy`() {
        val root = build(global = true).jsonObject

        assertEquals("42", root["env"]!!.jsonObject["xray.tun.fd"]!!.jsonPrimitive.content)
        assertEquals("tun", root["inbounds"]!!.jsonArray.first().jsonObject["protocol"]!!.jsonPrimitive.content)
        assertTrue("fakeDns" in root)
        val rules = root["routing"]!!.jsonObject["rules"]!!.jsonArray
        assertEquals("proxy", rules.last().jsonObject["outboundTag"]!!.jsonPrimitive.content)
    }

    @Test
    fun `smart config preserves priority and defaults unmatched traffic to direct`() {
        val root = build(global = false).jsonObject
        val rules = root["routing"]!!.jsonObject["rules"]!!.jsonArray

        assertEquals("idrug-health", rules[0].jsonObject["inboundTag"]!!.jsonArray.single().jsonPrimitive.content)
        assertEquals("proxy", rules[0].jsonObject["outboundTag"]!!.jsonPrimitive.content)
        assertEquals("dns-lookup", rules[1].jsonObject["inboundTag"]!!.jsonArray.single().jsonPrimitive.content)
        assertEquals("dns-out", rules[2].jsonObject["outboundTag"]!!.jsonPrimitive.content)
        assertEquals("block", rules[3].jsonObject["outboundTag"]!!.jsonPrimitive.content)
        assertTrue(rules.any { it.jsonObject["domain"]?.toString()?.contains("ads.example") == true })
        assertTrue(rules.any { it.jsonObject["domain"]?.toString()?.contains("vpn.example") == true })
        assertEquals("direct", rules.last().jsonObject["outboundTag"]!!.jsonPrimitive.content)
    }

    @Test
    fun `explicit sniffing opt out survives global smart global cache transitions`() {
        XrayConfigurationBuilder.resetRoutingCacheForTests()
        val descriptor = String(routingDescriptor.toCharArray())
        val productionGlobal = options(global = true).copy(
            trafficSniffingEnabled = false,
            blockQuicEnabled = false,
            muxEnabled = false,
            xudpEnabled = false
        )
        try {
            val global = json.parseToJsonElement(
                builder.buildLocalSocks(proxyOutbound(), productionGlobal, 28_108, descriptor)
            ).jsonObject
            val smart = json.parseToJsonElement(
                builder.buildLocalSocks(
                    proxyOutbound(),
                    productionGlobal.copy(globalProxy = false),
                    28_108,
                    descriptor
                )
            ).jsonObject
            val globalAgain = json.parseToJsonElement(
                builder.buildLocalSocks(proxyOutbound(), productionGlobal, 28_108, descriptor)
            ).jsonObject

            assertEquals(global["outbounds"], smart["outbounds"])
            assertEquals(global, globalAgain)
            val sniffing = smart["inbounds"]!!.jsonArray.single().jsonObject
                .getValue("sniffing").jsonObject
            assertEquals(
                "[\"fakedns\"]",
                sniffing.getValue("destOverride").jsonArray.toString()
            )
            val smartRules = smart["routing"]!!.jsonObject.getValue("rules").jsonArray
            assertTrue(smartRules.any {
                it.jsonObject["domain"]?.toString()?.contains("vpn.example") == true &&
                    it.jsonObject["outboundTag"]?.jsonPrimitive?.content == "proxy"
            })
            assertEquals(
                "direct",
                smartRules.last().jsonObject.getValue("outboundTag").jsonPrimitive.content
            )
            assertEquals(
                "proxy",
                globalAgain["routing"]!!.jsonObject.getValue("rules").jsonArray.last()
                    .jsonObject.getValue("outboundTag").jsonPrimitive.content
            )
        } finally {
            XrayConfigurationBuilder.resetRoutingCacheForTests()
        }
    }

    @Test
    fun `vision compatibility gate removes generic mux`() {
        val root = build(global = true, muxCompatible = false).jsonObject
        val proxy = root["outbounds"]!!.jsonArray.first().jsonObject

        assertFalse("mux" in proxy)
    }

    @Test
    fun `eligible outbound gets bounded mux`() {
        val root = build(global = true, muxCompatible = true).jsonObject
        val mux = root["outbounds"]!!.jsonArray.first().jsonObject["mux"]!!.jsonObject

        assertTrue(mux["enabled"]!!.jsonPrimitive.boolean)
        assertEquals(8, mux["concurrency"]!!.jsonPrimitive.content.toInt())
    }

    @Test(expected = IllegalArgumentException::class)
    fun `smart mode refuses an absent rules package`() {
        builder.build(proxyOutbound(), options(global = false), null)
    }

    @Test
    fun `explicit user rules remain active in global mode`() {
        val descriptor = routingDescriptor.replace(
            "\"rules\": []",
            "\"rules\": [{\"action\":\"direct\",\"domainRules\":[{\"type\":\"domainSuffix\",\"value\":\"local.example\"}],\"ipRules\":[]}]"
        )
        val root = json.parseToJsonElement(
            builder.buildLocalSocks(proxyOutbound(), options(global = true), 28_108, descriptor)
        ).jsonObject
        val rules = root["routing"]!!.jsonObject["rules"]!!.jsonArray

        assertTrue(rules.any {
            it.jsonObject["outboundTag"]?.jsonPrimitive?.content == "direct" &&
                it.jsonObject["domain"]?.toString()?.contains("local.example") == true
        })
        assertEquals("proxy", rules.last().jsonObject["outboundTag"]!!.jsonPrimitive.content)
    }

    @Test
    fun `routing cache is shared by builder instances and keyed by string identity`() {
        XrayConfigurationBuilder.resetRoutingCacheForTests()
        val descriptor = String(routingDescriptor.toCharArray())
        val outbound = proxyOutbound()
        val options = options(global = false)
        val builders = listOf(
            XrayConfigurationBuilder(json),
            XrayConfigurationBuilder(json)
        )
        val executor = Executors.newFixedThreadPool(builders.size)
        try {
            val ready = CountDownLatch(builders.size)
            val release = CountDownLatch(1)
            val builds = builders.map { independentBuilder ->
                executor.submit<String> {
                    ready.countDown()
                    check(release.await(5, TimeUnit.SECONDS))
                    independentBuilder.build(outbound, options, descriptor)
                }
            }
            assertTrue(ready.await(5, TimeUnit.SECONDS))
            release.countDown()
            val serializedBuilds = builds.map { it.get(5, TimeUnit.SECONDS) }
            val parsedBuilds = serializedBuilds.map { json.parseToJsonElement(it) }
            parsedBuilds.forEach { parsed -> assertEquals(parsedBuilds.first(), parsed) }

            val localBuilds = builders.map { independentBuilder ->
                independentBuilder.buildLocalSocks(
                    outbound,
                    options,
                    28_108,
                    descriptor
                )
            }.map { json.parseToJsonElement(it) }
            // Separate core owners intentionally have different ephemeral secrets;
            // routing/cache output must still be identical.
            localBuilds.forEach { parsed -> assertEquals(
                localBuilds.first().jsonObject.filterKeys { it != "inbounds" },
                parsed.jsonObject.filterKeys { it != "inbounds" }
            ) }

            val tunRules = parsedBuilds.first().jsonObject
                .getValue("routing").jsonObject
                .getValue("rules").jsonArray
            val localRules = localBuilds.first().jsonObject
                .getValue("routing").jsonObject
                .getValue("rules").jsonArray
            assertEquals(tunRules, localRules)
            assertTrue(tunRules.any {
                it.jsonObject["domain"]?.toString()?.contains("vpn.example") == true
            })
            assertEquals(
                "direct",
                tunRules.last().jsonObject.getValue("outboundTag").jsonPrimitive.content
            )

            assertEquals(Triple(1, 1, 1), XrayConfigurationBuilder.routingCacheStatsForTests())
            assertFalse(XrayConfigurationBuilder.routingCacheRetainsParsedRootForTests())

            builders.first().build(outbound, options.copy(globalProxy = true), descriptor)
            assertEquals(Triple(2, 2, 2), XrayConfigurationBuilder.routingCacheStatsForTests())
            assertFalse(XrayConfigurationBuilder.routingCacheRetainsParsedRootForTests())

            val equalButDistinctDescriptor = String(descriptor.toCharArray())
            assertEquals(descriptor, equalButDistinctDescriptor)
            assertFalse(descriptor === equalButDistinctDescriptor)
            XrayConfigurationBuilder(json).build(outbound, options, equalButDistinctDescriptor)
            assertEquals(Triple(3, 3, 3), XrayConfigurationBuilder.routingCacheStatsForTests())
            assertFalse(XrayConfigurationBuilder.routingCacheRetainsParsedRootForTests())
        } finally {
            executor.shutdownNow()
            XrayConfigurationBuilder.resetRoutingCacheForTests()
        }
    }

    private fun build(global: Boolean, muxCompatible: Boolean = false) =
        json.parseToJsonElement(
            builder.build(proxyOutbound(), options(global, muxCompatible), routingDescriptor)
        )

    private fun options(global: Boolean, muxCompatible: Boolean = false) =
        XrayConfigurationOptions(
            tunFd = 42,
            mtu = 1500,
            ipv6Enabled = true,
            dnsHijackEnabled = true,
            trafficSniffingEnabled = true,
            blockQuicEnabled = true,
            globalProxy = global,
            muxEnabled = true,
            xudpEnabled = true,
            muxCompatible = muxCompatible
        )

    private fun proxyOutbound() = json.parseToJsonElement(
        """{"protocol":"vless","sendThrough":"display-name","settings":{},"tag":"old"}"""
    ).jsonObject

    private val routingDescriptor = """
        {
          "proxyCurrent": {"domainSuffixes":["vpn.example"],"domainKeywords":[],"ipv4Cidrs":[],"ipv6Cidrs":[]},
          "adBlock": {"domainSuffixes":["ads.example"],"domainKeywords":[],"ipv4Cidrs":[],"ipv6Cidrs":[]},
          "rules": [],
          "bypassRules": []
        }
    """.trimIndent()
}
