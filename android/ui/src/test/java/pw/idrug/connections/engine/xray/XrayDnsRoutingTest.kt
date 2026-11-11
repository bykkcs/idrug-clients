package pw.idrug.connections.engine.xray

import java.io.File
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class XrayDnsRoutingTest {
    private val options = XrayConfigurationOptions(
        tunFd = 42, mtu = 1500, ipv6Enabled = true, dnsHijackEnabled = true,
        trafficSniffingEnabled = true, blockQuicEnabled = false, globalProxy = false,
        muxEnabled = false, xudpEnabled = false, muxCompatible = false
    )
    private val routing = """{
        "proxyCurrent":{"domainSuffixes":["sniffed.idrug.invalid"],"domainKeywords":[],
            "ipv4Cidrs":["203.0.113.0/24"],"ipv6Cidrs":["2001:db8:abcd::/48"]},
        "rules":[],"bypassRules":[]
    }""".trimIndent()

    private fun build(options: XrayConfigurationOptions) = Json.parseToJsonElement(
        XrayConfigurationBuilder().buildLocalSocks(
            Json.parseToJsonElement("""{"protocol":"socks","settings":{"servers":[{"address":"127.0.0.1","port":1080}]}}""").jsonObject,
            options, 28108, routing
        )
    ).jsonObject

    @Test
    fun `real DNS is available to IP rules even with hijacking disabled`() {
        for (provider in listOf("cloudflare", "google", "adguard")) {
            for (hijack in listOf(true, false)) {
                val root = build(options.copy(dnsProvider = provider, dnsHijackEnabled = hijack))
                val dns = root.getValue("dns").jsonObject
                val servers = dns.getValue("servers").jsonArray
                assertEquals(hijack, servers.first().toString() == "\"fakedns\"")
                assertEquals(XrayDnsPolicy.forProvider(provider).dohServers,
                    servers.filter { it.toString() != "\"fakedns\"" }.map {
                        it.jsonObject.getValue("address").jsonPrimitive.content
                    })
                val routing = root.getValue("routing").jsonObject
                assertEquals("IPOnDemand", routing.getValue("domainStrategy").jsonPrimitive.content)
                val first = routing.getValue("rules").jsonArray[1].jsonObject
                assertEquals(dns.getValue("tag"), first.getValue("inboundTag").jsonArray.single())
                assertEquals("proxy", first.getValue("outboundTag").jsonPrimitive.content)
            }
        }
    }

    @Test
    fun `non address DNS cannot use the physical path or leak address hints`() {
        val root = build(options)
        val outbound = root.getValue("outbounds").jsonArray.map { it.jsonObject }
            .single { it["protocol"]?.jsonPrimitive?.content == "dns" }
        assertFalse(outbound.containsKey("proxySettings"))
        assertEquals("proxy", outbound.getValue("streamSettings").jsonObject
            .getValue("sockopt").jsonObject.getValue("dialerProxy").jsonPrimitive.content)
        val settings = outbound.getValue("settings").jsonObject
        assertEquals("tcp", settings.getValue("rewriteNetwork").jsonPrimitive.content)
        assertEquals("one.one.one.one", settings.getValue("rewriteAddress").jsonPrimitive.content)
        val hintRule = settings.getValue("rules").jsonArray[1].jsonObject
        assertEquals("64,65", hintRule.getValue("qType").jsonPrimitive.content)
        assertEquals("return", hintRule.getValue("action").jsonPrimitive.content)
        assertEquals("0", hintRule.getValue("rCode").jsonPrimitive.content)
        assertTrue(root.getValue("inbounds").jsonArray.single().jsonObject
            .getValue("sniffing").jsonObject.getValue("routeOnly").jsonPrimitive.boolean)
    }

    @Test
    fun `runtime has only its ordinary loopback SOCKS inbound`() {
        val inbounds = build(options).getValue("inbounds").jsonArray
        assertEquals(1, inbounds.size)
        assertEquals("socks", inbounds.single().jsonObject.getValue("protocol").jsonPrimitive.content)
        assertEquals("127.0.0.1", inbounds.single().jsonObject.getValue("listen").jsonPrimitive.content)
    }

    @Test
    fun `enabled IPv6 never reaches Smart Routing direct fallback`() {
        val withIpv6 = build(options).getValue("routing").jsonObject
            .getValue("rules").jsonArray.map { it.jsonObject }
        val ipv6Rule = withIpv6.single { rule ->
            rule["ip"]?.jsonArray?.any { it.jsonPrimitive.content == "::/0" } == true
        }
        assertEquals("proxy", ipv6Rule.getValue("outboundTag").jsonPrimitive.content)

        val withoutIpv6 = build(options.copy(ipv6Enabled = false)).getValue("routing").jsonObject
            .getValue("rules").jsonArray.map { it.jsonObject }
        val blocked = withoutIpv6.single { rule ->
            rule["ip"]?.jsonArray?.any { it.jsonPrimitive.content == "::/0" } == true
        }
        assertEquals("block", blocked.getValue("outboundTag").jsonPrimitive.content)
    }

    @Test
    fun `export production routing fixtures for pinned core behavioral tests`() {
        val directory = File("build/generated-xray-configs")
        assertTrue(directory.isDirectory || directory.mkdirs())
        File(directory, "dns-routing-smart.json").writeText(build(options).toString())
        File(directory, "dns-routing-global.json").writeText(build(options.copy(globalProxy = true)).toString())
        File(directory, "dns-routing-no-hijack.json").writeText(build(options.copy(dnsHijackEnabled = false)).toString())
        assertFalse(build(options.copy(ipv6Enabled = false)).getValue("dns").toString().contains("UseIP\""))
    }
}
