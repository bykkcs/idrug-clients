package pw.idrug.connections.engine.fullprofile

import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test
import pw.idrug.connections.engine.data.model.*
import pw.idrug.connections.engine.data.network.*
import pw.idrug.connections.engine.xray.*
import pw.idrug.connections.engine.mihomo.MihomoFullProfileCompiler
import pw.idrug.connections.engine.vpn.ProxyCoreChoice

class FullProfileContractTest {
    private fun raw(address: String = "192.0.2.1") = Json.parseToJsonElement("""
        {"remarks":"Same name","inbounds":[],"outbounds":[
          {"tag":"proxy","protocol":"vless","settings":{"vnext":[{"address":"$address","port":443,
            "users":[{"id":"73c05d91-fdaf-4676-a285-d1659dfed146","encryption":"none"}]}]},
            "streamSettings":{"network":"tcp","security":"tls","tlsSettings":{"serverName":"example.com"}}},
          {"tag":"direct","protocol":"freedom"}],
          "dns":{"queryStrategy":"UseIPv4","servers":["1.1.1.1"]},
          "routing":{"rules":[{"type":"field","network":"tcp,udp","outboundTag":"proxy"}]}}
    """).jsonObject

    private val options = XrayConfigurationOptions(-1, 1400, true, true, false, false,
        true, false, false, false)

    @Test fun rawAndEnvelopeRejectSameStartContractViolations() {
        val good = raw()
        val outbounds = good.getValue("outbounds").jsonArray
        val reversed = JsonObject(good + ("outbounds" to JsonArray(outbounds.reversed())))
        val noDns = JsonObject(good - "dns")
        for (bad in listOf(reversed, noDns)) {
            assertThrows(IllegalArgumentException::class.java) { SubscriptionProfileParser.parseDocument(bad.toString()) }
            val envelope = buildJsonObject {
                put("type", "idrug-full-profiles"); put("version", 1)
                put("resources", buildJsonObject { put("domain", buildJsonObject {}); put("ip", buildJsonObject {}) })
                put("profiles", JsonArray(listOf(bad)))
            }
            assertThrows(IllegalArgumentException::class.java) { SubscriptionProfileParser.parseDocument(envelope.toString()) }
        }
    }

    @Test fun refusesMissingTargetsAndMultipleBalancersBeforeSave() {
        val good = raw()
        val group = buildJsonObject {
            put("tag", "auto"); put("selector", JsonArray(listOf(JsonPrimitive("proxy"))))
            put("strategy", buildJsonObject { put("type", "leastPing") })
        }
        val multiple = JsonObject(good + ("routing" to buildJsonObject {
            put("rules", good.getValue("routing").jsonObject.getValue("rules"))
            put("balancers", JsonArray(listOf(group, group)))
        }))
        assertThrows(IllegalArgumentException::class.java) { SubscriptionProfileParser.parseDocument(multiple.toString()) }
        val unknown = good.toString().replace("\"outboundTag\":\"proxy\"", "\"outboundTag\":\"missing\"")
        assertThrows(IllegalArgumentException::class.java) { SubscriptionProfileParser.parseDocument(unknown) }
    }

    @Test fun disablingSniffKeepsSyntheticAddressRestorationButNoContentSniffing() {
        val full = FullProxyProfile.fromJson(raw()).fullProfile!!
        val xray = Json.parseToJsonElement(FullProfileCompiler.build(full, null, options,
            20001, 20002, LocalProxyCredentials.create(), null)).jsonObject
        val inbound = xray.getValue("inbounds").jsonArray.first().jsonObject
        val sniff = inbound.getValue("sniffing").jsonObject
        assertEquals(listOf("fakedns"), sniff.getValue("destOverride").jsonArray.map { it.jsonPrimitive.content })
        assertTrue(sniff.getValue("enabled").jsonPrimitive.boolean)
        assertEquals(setOf("198.18.0.0/15", "fc00::/96"), xray.getValue("fakeDns").jsonArray
            .map { it.jsonObject.getValue("ipPool").jsonPrimitive.content }.toSet())
        val mihomo = Json.parseToJsonElement(MihomoFullProfileCompiler.build(full, null, options,
            20001, 20002, LocalProxyCredentials.create(), null)).jsonObject
        assertFalse(mihomo.getValue("sniffer").jsonObject.getValue("enable").jsonPrimitive.boolean)
        assertEquals("redir-host", mihomo.getValue("dns").jsonObject.getValue("enhanced-mode").jsonPrimitive.content)
    }

    @Test fun mihomoFullProfileCorrectsAmbiguousDnsMappingsWithoutRewritingDestination() {
        val full = FullProxyProfile.fromJson(raw()).fullProfile!!
        val root = Json.parseToJsonElement(MihomoFullProfileCompiler.build(full,null,
            options.copy(trafficSniffingEnabled=true),20001,20002,LocalProxyCredentials.create(),null)).jsonObject
        val sniff = root.getValue("sniffer").jsonObject
        assertEquals(JsonPrimitive(true),sniff["force-dns-mapping"])
        assertEquals(JsonPrimitive(false),sniff["override-destination"])
    }
    @Test fun mihomoFullProfileDoesNotSilenceExplicitDiagnostics() {
        val full = FullProxyProfile.fromJson(raw()).fullProfile!!
        fun level(enabled: Boolean) = Json.parseToJsonElement(MihomoFullProfileCompiler.build(full,null,
            options.copy(diagnosticLoggingEnabled=enabled),20001,20002,LocalProxyCredentials.create(),null))
            .jsonObject.getValue("log-level").jsonPrimitive.content
        assertEquals("silent",level(false))
        assertEquals("debug",level(true))
    }

    @Test fun duplicateNamesAreDistinctAndOldSelectedEndpointMigratesUnambiguously() {
        val oldA = FullProxyProfile.fromJson(raw("192.0.2.1"))
        val oldB = FullProxyProfile.fromJson(raw("192.0.2.2"))
        assertEquals(oldA.id, oldB.id) // Pre-fix representation collision.
        val imported = SubscriptionProfileParser.parseDocument(JsonArray(listOf(raw("192.0.2.1"), raw("192.0.2.2"))).toString()).profiles
        val scoped = FullProfileIdentity.assign(imported, "subscription-one")
        assertEquals(2, scoped.map { it.id }.distinct().size)
        assertEquals("192.0.2.2", FullProfileIdentity.selectedReplacement(scoped, oldB)!!.serverAddress)
        val other = FullProfileIdentity.assign(imported, "subscription-two")
        assertTrue(scoped.map { it.id }.toSet().intersect(other.map { it.id }.toSet()).isEmpty())
    }

    @Test fun ordinaryEndpointRefreshKeepsNamespacedIdentityAndSelection() {
        val before = FullProfileIdentity.assign(listOf(FullProxyProfile.fromJson(raw("192.0.2.1"))), "owner").single()
        val after = FullProfileIdentity.assign(listOf(FullProxyProfile.fromJson(raw("192.0.2.2"))), "owner").single()
        assertEquals(before.id, after.id)
        assertEquals(after, FullProfileIdentity.selectedReplacement(listOf(after), before))
    }

    @Test fun sharedRoutingRevisionDoesNotChangeDuplicateEndpointIdentities() {
        val originals = listOf(raw("192.0.2.1"), raw("192.0.2.2"))
        val before = FullProfileIdentity.assign(originals.map { FullProxyProfile.fromJson(it, "old-resources") }, "owner")
        val after = FullProfileIdentity.assign(originals.map { source ->
            FullProxyProfile.fromJson(JsonObject(source + ("policy" to buildJsonObject { putJsonObject("system") { } })), "new-resources")
        }, "owner")
        assertEquals(before.map { it.id }, after.map { it.id })
        assertEquals(after[1], FullProfileIdentity.selectedReplacement(after, before[1]))
    }

    @Test fun mihomoPreservesNonDefaultUdpDnsPortAndRejectsUnsupportedDnsSemantics() {
        assertEquals("udp://77.88.8.8:5353", MihomoFullProfileCompiler.dnsServerAddress(buildJsonObject {
            put("address", "77.88.8.8"); put("port", 5353)
        }))
        val unsupported = JsonObject(raw() + ("dns" to buildJsonObject {
            putJsonArray("servers") { add(buildJsonObject {
                put("address", "77.88.8.8"); put("expectIPs", JsonArray(listOf(JsonPrimitive("192.0.2.0/24"))))
            }) }
        }))
        val profiles = SubscriptionProfileParser.parseDocument(unsupported.toString()).profiles
        FullProfileValidation.validate(profiles, null, ProxyCoreChoice.XRAY)
        assertThrows(IllegalArgumentException::class.java) {
            FullProfileValidation.validate(profiles, null, ProxyCoreChoice.MIHOMO)
        }
    }
}
