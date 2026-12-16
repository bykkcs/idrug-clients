package pw.idrug.connections.engine.fullprofile

import java.io.File
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test
import pw.idrug.connections.engine.data.model.*
import pw.idrug.connections.engine.data.network.*
import pw.idrug.connections.engine.xray.*

class FullProfileTest {
    private val profiles = Json.parseToJsonElement(javaClass.getResource("/full-profile/profiles.json")!!.readText()).jsonArray
    private val resources = buildJsonObject {
        putJsonObject("domain") {
            put("ru-direct", JsonArray(listOf("domain:example.ru").map(::JsonPrimitive)))
            put("ru-proxy", JsonArray(listOf("domain:proxy.example", "regexp:^api[0-9]+\\.example$").map(::JsonPrimitive)))
            put("private", JsonArray(listOf("domain:localhost").map(::JsonPrimitive)))
        }
        putJsonObject("ip") {
            put("ru-direct", JsonArray(listOf("192.0.2.0/24").map(::JsonPrimitive)))
            put("ru-proxy", JsonArray(listOf("198.51.100.0/24").map(::JsonPrimitive)))
            put("private", JsonArray(listOf("10.0.0.0/8").map(::JsonPrimitive)))
        }
    }
    private fun envelope(r: JsonObject = resources) = buildJsonObject {
        put("type", "idrug-full-profiles"); put("version", 1); put("resources", r); put("profiles", profiles)
    }.toString()
    private val options = XrayConfigurationOptions(tunFd = -1, mtu = 1400, ipv6Enabled = true,
        dnsHijackEnabled = true, trafficSniffingEnabled = true, blockQuicEnabled = false,
        globalProxy = true, muxEnabled = false, xudpEnabled = false, muxCompatible = false)
    private val credentials = LocalProxyCredentials.create()
    @Test fun preservesWholeProgramAndSharesResources() {
        val doc = SubscriptionProfileParser.parseDocument(envelope())
        assertEquals(10, doc.profiles.size)
        assertEquals(1, doc.profiles.count { it.fullProfile!!.automatic })
        assertEquals(1, doc.profiles.map { it.fullProfile!!.resourcesId }.distinct().size)
        assertEquals(10, FullProfileProbePlan.outbounds(doc.profiles.first().fullProfile!!).size)
        assertEquals(1, FullProfileProbePlan.outbounds(doc.profiles.last().fullProfile!!).size)
        val raw = profiles.first().jsonObject
        assertEquals(raw, doc.profiles.first().fullProfile!!.xray)
    }
    @Test fun endpointUpdatePreservesProfileIdentity() {
        val before = FullProxyProfile.fromJson(profiles.first().jsonObject)
        val changed = profiles.first().toString().replace("192.0.2.10", "192.0.2.11")
        val after = FullProxyProfile.fromJson(Json.parseToJsonElement(changed).jsonObject)
        assertEquals(before.id, after.id)
    }
    @Test fun localResourcesDetectCorruptionAndDoNotDuplicate() {
        val dir = java.nio.file.Files.createTempDirectory("full-resources").toFile()
        try {
            val store = FullProfileResources(dir)
            val id = store.put(resources)
            assertEquals(id, store.put(resources)); assertEquals(1, dir.list()!!.size)
            assertEquals(resources, store.read(id))
            val file = File(dir, id)
            file.writeText(file.readText().replace("example.ru", "invalid.ru"))
            assertThrows(IllegalStateException::class.java) { store.read(id) }
            assertEquals(id, store.put(resources))
            assertEquals(resources, store.read(id))
            assertEquals(1, dir.list()!!.size)
        } finally { dir.deleteRecursively() }
    }
    @Test fun rejectsUnknownEnvelopeBeforeReplacingSubscription() {
        assertThrows(IllegalArgumentException::class.java) {
            SubscriptionProfileParser.parseDocument(envelope().replace("\"version\":1", "\"version\":2"))
        }
    }
    @Test fun retainsBalancerDnsAndAuthenticatedHealthPathInXray() {
        val p = FullProxyProfile.fromJson(profiles.first().jsonObject).fullProfile!!
        val root = Json.parseToJsonElement(FullProfileCompiler.build(p,resources,options,20001,20002,credentials,null)).jsonObject
        val routing = root.getValue("routing").jsonObject
        assertEquals(profiles.first().jsonObject["routing"]!!.jsonObject["balancers"], routing["balancers"])
        assertEquals("auto-entry", routing["rules"]!!.jsonArray.first().jsonObject["balancerTag"]!!.jsonPrimitive.content)
        assertEquals(FullProfileCompiler.INBOUND, routing["rules"]!!.jsonArray[1].jsonObject["inboundTag"]!!.jsonArray.single().jsonPrimitive.content)
        assertFalse(root.toString().contains("geosite:")); assertFalse(root.toString().contains("geoip:"))
        assertFalse("stats" in root)
        root["observatory"]?.jsonObject?.let { obs ->
            assertEquals(false, obs.getValue("enableConcurrency").jsonPrimitive.boolean)
            assertEquals("180s", obs.getValue("probeInterval").jsonPrimitive.content)
        }
        root["inbounds"]!!.jsonArray.forEach { inbound ->
            assertEquals("127.0.0.1",inbound.jsonObject["listen"]!!.jsonPrimitive.content)
            assertEquals("password",inbound.jsonObject["settings"]!!.jsonObject["auth"]!!.jsonPrimitive.content)
        }
    }
    @Test fun respectsGoIntervalsInBothObservatories() {
        for ((input, expected) in mapOf("1h30m" to "1h30m", "2m59.999s" to "180s",
            "+2m60000ms" to "+2m60000ms", ".5h" to ".5h", "4mXYZ" to "180s",
            "999999999999h" to "180s")) {
            val raw = JsonObject(profiles.first().jsonObject + mapOf(
                "observatory" to buildJsonObject { put("probeInterval", input) },
                "burstObservatory" to buildJsonObject { putJsonObject("pingConfig") { put("interval", input) } }
            ))
            val profile = FullProxyProfile.fromJson(raw).fullProfile!!
            val config = Json.parseToJsonElement(FullProfileCompiler.build(profile, resources, options,
                20001, 20002, credentials, null)).jsonObject
            assertEquals(input, expected, config.getValue("observatory").jsonObject.getValue("probeInterval").jsonPrimitive.content)
            assertEquals(input, expected, config.getValue("burstObservatory").jsonObject
                .getValue("pingConfig").jsonObject.getValue("interval").jsonPrimitive.content)
        }
    }

    @Test fun missingRulesAreAnErrorNotDirectFallback() {
        val p = FullProxyProfile.fromJson(profiles.first().jsonObject).fullProfile!!
        assertThrows(IllegalArgumentException::class.java) { FullProfileCompiler.expand(p, JsonObject(emptyMap())) }
    }
    @Test fun standaloneCountryDatabaseSurvivesBothImportChecksAndStart() {
        val raw = profiles.first().toString().replace("geoip:ru-direct", "geoip:ru-country")
        val document = SubscriptionProfileParser.parseDocument("[$raw]")
        FullProfileValidation.validate(document.profiles, document.resources,
            pw.idrug.connections.engine.vpn.ProxyCoreChoice.XRAY)
        val profile = document.profiles.single().fullProfile!!
        assertEquals(Json.parseToJsonElement(raw), profile.xray)
        val compiled = FullProfileCompiler.build(profile, null, options, 20001, 20002, credentials, null)
        assertFalse(compiled.contains("geoip:ru-country"))
    }

    @Test fun smartOverlayUsesDownloadedRulesOnlyWhenSelected() {
        val profile = FullProxyProfile.fromJson(profiles.first().jsonObject).fullProfile!!
        val descriptor = """{"proxyCurrent":{"domainSuffixes":["overlay.example"]}}"""
        fun compile(overlay: Boolean) = FullProfileCompiler.build(profile, resources,
            options.copy(globalProxy = false, applyDownloadedSmartRules = overlay),
            20001, 20002, credentials, descriptor)
        assertFalse(compile(false).contains("overlay.example"))
        val routing = Json.parseToJsonElement(compile(true)).jsonObject.getValue("routing").jsonObject
        val rule = routing.getValue("rules").jsonArray.first { it.toString().contains("overlay.example") }
        assertEquals("auto-entry", rule.jsonObject.getValue("balancerTag").jsonPrimitive.content)
    }

    @Test fun mixedDeliveryKeepsCdnAndAmnezia() {
        val mix = Json.parseToJsonElement(javaClass.getResource("/full-profile/mixed.json")!!.readText()).jsonArray
        val raw = JsonObject(Json.parseToJsonElement(envelope()).jsonObject + ("profiles" to mix)).toString()
        val doc = SubscriptionProfileParser.parseDocument(raw)
        assertEquals(12, doc.profiles.size)
        assertEquals(1, doc.profiles.count { it.outboundProtocol == OutboundProtocol.AMNEZIA_WG })
        val cdn = doc.profiles.first { it.serverAddress == "cdn.example" }
        assertTrue(FullProfileCompiler.build(cdn.fullProfile!!,resources,options,20001,20002,credentials,null).contains("cdn.example"))
    }
    @Test fun verifyActualIncyDeliveryWhenSupplied() {
        val source = System.getenv("IDRUG_INCY_FIXTURE")?.let(::File) ?: return
        val raw = source.readText()
        val entries = Json.parseToJsonElement(raw).jsonArray
        val document = SubscriptionProfileParser.parseDocument(raw)
        assertEquals(entries.size, document.profiles.size)
        FullProfileValidation.validate(document.profiles, document.resources,
            pw.idrug.connections.engine.vpn.ProxyCoreChoice.XRAY)
        val output = System.getenv("IDRUG_INCY_COMPILED")?.let(::File)
        document.profiles.forEachIndexed { index, config ->
            val full = config.fullProfile!!
            assertEquals(entries[index], full.xray)
            val runtime = FullProfileCompiler.build(full, null, options, 41100 + index * 2,
                41101 + index * 2, credentials, null)
            output?.let { File(it, "$index.json").writeText(runtime) }
        }
    }

    @Test fun emitsNativeValidationFixtures() {
        val dir = System.getenv("IDRUG_FULL_FIXTURES")?.let(::File) ?: return
        dir.mkdirs()
        val real = System.getenv("IDRUG_FULL_RESOURCES")?.let { Json.parseToJsonElement(File(it).readText()).jsonObject } ?: resources
        SubscriptionProfileParser.parseDocument(envelope(real)).profiles.forEachIndexed { i,c ->
            File(dir,"xray-$i.json").writeText(FullProfileCompiler.build(c.fullProfile!!,real,options,20001,20002,credentials,null))
        }
    }
}
