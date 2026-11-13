package pw.idrug.connections.engine.xray

import java.io.File
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test

class XraySocketPolicyTest {
    private val builder = XrayConfigurationBuilder()
    private val protocols = listOf("vless", "trojan", "socks", "shadowsocks")
    private val transports = listOf("tcp", "ws", "httpupgrade", "xhttp", "grpc")
    private val defaults = XrayConfigurationOptions(
        tunFd = 42,
        mtu = 1500,
        ipv6Enabled = true,
        dnsHijackEnabled = true,
        trafficSniffingEnabled = true,
        blockQuicEnabled = false,
        globalProxy = true,
        muxEnabled = false,
        xudpEnabled = false,
        muxCompatible = true
    )
    private val routing = """{
        "proxyCurrent":{"domainSuffixes":["example.test"],"domainKeywords":[],"ipv4Cidrs":[],"ipv6Cidrs":[]},
        "rules":[],"bypassRules":[]
    }""".trimIndent()

    @Test
    fun `every generated proxy transport and direct outbound gets TCP policy`() {
        for (protocol in protocols) {
            for (transport in transports) {
                val source = proxy(protocol, transport)
                for (root in listOf(
                    build(source),
                    Json.parseToJsonElement(builder.build(source, defaults, routing)).jsonObject
                )) {
                    val outbounds = root.getValue("outbounds").jsonArray.map { it.jsonObject }
                    val generated = outbounds.single { it.getValue("tag").jsonPrimitive.content == "proxy" }
                    assertEquals(source["settings"], generated["settings"])
                    assertEquals(transport, generated.getValue("streamSettings").jsonObject
                        .getValue("network").jsonPrimitive.content)
                    assertPolicy(generated.getValue("streamSettings").jsonObject)
                    assertPolicy(outbounds.single {
                        it.getValue("protocol").jsonPrimitive.content == "freedom"
                    }.getValue("streamSettings").jsonObject, idle = 300, interval = 60)
                    outbounds.filter {
                        it.getValue("protocol").jsonPrimitive.content == "blackhole"
                    }.forEach { assertFalse("streamSettings" in it) }
                    // DNS forwards through the proxy; it does not own a physical
                    // TCP socket. Xray 26.9.9 requires dialerProxy in sockopt.
                    outbounds.filter {
                        it.getValue("protocol").jsonPrimitive.content == "dns"
                    }.forEach {
                        assertEquals(parse("""{"sockopt":{"dialerProxy":"proxy"}}"""),
                            it.getValue("streamSettings"))
                    }
                }
            }
        }
    }

    @Test
    fun `positive overrides survive while zero values do not reenable 45 second defaults`() {
        for (protocol in protocols + "freedom") {
            val overrides = parse("""{"tcpKeepAliveIdle":600,"tcpKeepAliveInterval":90,"tcpUserTimeout":25000,"mark":17}""")
            val preserved = XraySocketPolicy.apply(withSocketOptions(proxy(protocol), overrides))
            assertEquals(overrides, preserved.getValue("streamSettings").jsonObject.getValue("sockopt"))
            val zeros = withSocketOptions(proxy(protocol), parse("""{"tcpKeepAliveIdle":0,"tcpKeepAliveInterval":0}"""))
            assertPolicy(XraySocketPolicy.apply(zeros).getValue("streamSettings").jsonObject,
                idle = if (protocol == "freedom") 300 else 30,
                interval = if (protocol == "freedom") 60 else 10)
        }
    }

    @Test
    fun `explicit disable is normalized and conflicting signs fail before core startup`() {
        for (options in listOf(
            """{"tcpKeepAliveIdle":-1}""",
            """{"tcpKeepAliveInterval":-1}""",
            """{"tcpKeepAliveIdle":0,"tcpKeepAliveInterval":-1}""",
            """{"tcpKeepAliveIdle":-1,"tcpKeepAliveInterval":-1}"""
        )) {
            val stream = XraySocketPolicy.apply(withSocketOptions(proxy("vless"), parse(options)))
                .getValue("streamSettings").jsonObject
            assertPolicy(stream, -1, -1)
        }
        for (options in listOf(
            """{"tcpKeepAliveIdle":300,"tcpKeepAliveInterval":-1}""",
            """{"tcpKeepAliveIdle":-1,"tcpKeepAliveInterval":60}"""
        )) {
            assertThrows(IllegalArgumentException::class.java) {
                build(withSocketOptions(proxy("vless"), parse(options)))
            }
        }
    }

    @Test
    fun `UDP transports and non-dialing outbounds receive no TCP options`() {
        for (transport in listOf("kcp", "mkcp", "hysteria")) {
            val source = proxy("vless", transport)
            val result = XraySocketPolicy.apply(source)
            assertEquals(source, result)
        }
        for (protocol in listOf("blackhole", "dns", "wireguard")) {
            val source = parse("""{"protocol":"$protocol","settings":{}}""")
            assertEquals(source, XraySocketPolicy.apply(source))
        }
    }

    @Test
    fun `XHTTP separate download dialing receives an independent policy`() {
        for (transportKey in listOf("xhttpSettings", "splithttpSettings")) {
            for (insideExtra in listOf(false, true)) {
                val download = """{"address":"127.0.0.1","port":7443,"network":"xhttp",
                    "xhttpSettings":{"path":"/download"},"sockopt":{"tcpKeepAliveIdle":700}}""".trimIndent()
                val settings = if (insideExtra) """{"extra":{"downloadSettings":$download}}"""
                    else """{"downloadSettings":$download}"""
                val source = proxy("vless", "xhttp")
                val stream = source.getValue("streamSettings").jsonObject
                val updated = JsonObject(source + ("streamSettings" to JsonObject(
                    stream.filterKeys { it != "xhttpSettings" } + (transportKey to parse(settings))
                )))
                val result = build(updated).getValue("outbounds").jsonArray.first().jsonObject
                    .getValue("streamSettings").jsonObject
                assertPolicy(result)
                val xhttp = result.getValue(transportKey).jsonObject
                val location = if (insideExtra) xhttp.getValue("extra").jsonObject else xhttp
                val resultDownload = location.getValue("downloadSettings").jsonObject
                assertPolicy(resultDownload, idle = 700)
                assertEquals("127.0.0.1", resultDownload.getValue("address").jsonPrimitive.content)
                assertEquals(7443, resultDownload.getValue("port").jsonPrimitive.int)
            }
        }
    }

    @Test
    fun `multiplexing retains policy and protocol-specific UDP settings`() {
        for (xudp in listOf(false, true)) {
            val root = build(proxy("vless"), defaults.copy(muxEnabled = true, xudpEnabled = xudp))
            val outbound = root.getValue("outbounds").jsonArray.first().jsonObject
            assertPolicy(outbound.getValue("streamSettings").jsonObject)
            val mux = outbound.getValue("mux").jsonObject
            assertTrue(mux.getValue("enabled").jsonPrimitive.boolean)
            assertEquals(if (xudp) 8 else -1, mux.getValue("xudpConcurrency").jsonPrimitive.int)
        }
    }

    @Test
    fun `runtime updates retain reverse pools and FakeDNS sniffing even when issuance stops`() {
        val baseline = build(proxy("vless"))
        val pools = baseline.getValue("fakeDns")
        assertEquals(setOf("198.18.0.0/15", "fc00::/96"), pools.jsonArray.map {
            it.jsonObject.getValue("ipPool").jsonPrimitive.content
        }.toSet())
        repeat(2) {
            for ((name, options) in updateCases()) {
                val root = build(proxy("vless"), options)
                assertEquals("Reverse pools changed for $name", pools, root["fakeDns"])
                val sniff = root.getValue("inbounds").jsonArray.single().jsonObject
                    .getValue("sniffing").jsonObject
                assertTrue(sniff.getValue("enabled").jsonPrimitive.boolean)
                assertTrue(sniff.getValue("destOverride").jsonArray.any {
                    it.jsonPrimitive.content == "fakedns"
                })
                assertTrue(sniff.getValue("routeOnly").jsonPrimitive.boolean)
                assertTrue("dns" in root)
                assertEquals(options.dnsHijackEnabled, root.getValue("dns").jsonObject
                    .getValue("servers").jsonArray.any { it.toString() == "\"fakedns\"" })
            }
        }
    }

    @Test
    fun `export actual builder configurations for pinned core parser and continuity tests`() {
        // Generated only under build/: the Go bridge tests consume these exact
        // production builder outputs rather than hand-written approximations.
        val output = File("build/generated-xray-configs")
        assertTrue(output.isDirectory || output.mkdirs())
        for (protocol in protocols) {
            for (transport in transports) {
                File(output, "$protocol-$transport.json").writeText(build(proxy(protocol, transport)).toString())
            }
        }
        for ((name, options) in updateCases()) {
            File(output, "update-$name.json").writeText(build(proxy("vless"), options).toString())
        }
        val source = proxy("vless", "xhttp")
        val stream = source.getValue("streamSettings").jsonObject
        val separate = JsonObject(source + ("streamSettings" to JsonObject(stream + (
            "xhttpSettings" to parse("""{"path":"/upload","extra":{"downloadSettings":{
              "address":"127.0.0.1","port":7443,"network":"xhttp","xhttpSettings":{"path":"/download"}
            }}}""".trimIndent())
        ))))
        File(output, "vless-xhttp-download.json").writeText(build(separate).toString())
    }

    private fun updateCases() = linkedMapOf(
        "baseline" to defaults,
        "routing" to defaults.copy(globalProxy = false),
        "sniffing" to defaults.copy(trafficSniffingEnabled = false),
        "dns-hijack-off" to defaults.copy(dnsHijackEnabled = false),
        "quic" to defaults.copy(blockQuicEnabled = true),
        "mux" to defaults.copy(muxEnabled = true),
        "xudp" to defaults.copy(muxEnabled = true, xudpEnabled = true),
        "ipv6-off" to defaults.copy(ipv6Enabled = false),
        "dns-and-ipv6-off" to defaults.copy(dnsHijackEnabled = false, ipv6Enabled = false)
    )

    private fun build(source: JsonObject, options: XrayConfigurationOptions = defaults) =
        Json.parseToJsonElement(builder.buildLocalSocks(source, options, 28108, routing)).jsonObject

    private fun withSocketOptions(source: JsonObject, options: JsonObject): JsonObject {
        val stream = source.getValue("streamSettings").jsonObject
        return JsonObject(source + ("streamSettings" to JsonObject(stream + ("sockopt" to options))))
    }

    private fun assertPolicy(stream: JsonObject, idle: Int = 30, interval: Int = 10) {
        val options = stream.getValue("sockopt").jsonObject
        assertEquals(idle, options.getValue("tcpKeepAliveIdle").jsonPrimitive.int)
        assertEquals(interval, options.getValue("tcpKeepAliveInterval").jsonPrimitive.int)
        assertEquals(12000, options.getValue("tcpUserTimeout").jsonPrimitive.int)
    }

    private fun proxy(protocol: String, transport: String = "tcp"): JsonObject {
        val settings = when (protocol) {
            "vless" -> """{"vnext":[{"address":"127.0.0.1","port":7443,"users":[{
                "id":"00000000-0000-4000-8000-000000000001","encryption":"none"}]}]}"""
            "trojan" -> """{"servers":[{"address":"127.0.0.1","port":7443,"password":"test-only"}]}"""
            "socks" -> """{"servers":[{"address":"127.0.0.1","port":1080}]}"""
            "shadowsocks" -> """{"servers":[{"address":"127.0.0.1","port":7443,"method":"aes-128-gcm","password":"test-only"}]}"""
            "freedom" -> """{"targetStrategy":"AsIs"}"""
            else -> error("Unexpected fixture protocol $protocol")
        }
        val stream = linkedMapOf<String, JsonElement>("network" to JsonPrimitive(transport))
        if (protocol == "trojan") {
            stream["security"] = JsonPrimitive("tls")
            stream["tlsSettings"] = parse("""{"serverName":"example.test"}""")
        }
        when (transport) {
            "ws" -> stream["wsSettings"] = parse("""{"path":"/test"}""")
            "httpupgrade" -> stream["httpupgradeSettings"] = parse("""{"path":"/test"}""")
            "xhttp" -> stream["xhttpSettings"] = parse("""{"path":"/test"}""")
            "grpc" -> stream["grpcSettings"] = parse("""{"serviceName":"test-service"}""")
        }
        return JsonObject(mapOf(
            "protocol" to JsonPrimitive(protocol),
            "settings" to parse(settings.trimIndent()),
            "streamSettings" to JsonObject(stream)
        ))
    }

    private fun parse(value: String) = Json.parseToJsonElement(value).jsonObject
}
