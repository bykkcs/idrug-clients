package pw.idrug.connections.engine.data.network

import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test

class SubscriptionRoutingAssetsTest {
    private val header = "incy://autorouting/onadd/https://assets.example/routing.json"
    private val profile = Json.parseToJsonElement(javaClass.getResource("/full-profile/profiles.json")!!.readText())
        .jsonArray.last().jsonObject
    private fun field(key: Int, value: ByteArray) = byteArrayOf((key * 8 + 2).toByte(), value.size.toByte()) + value
    private val site = field(1, field(1, "CUSTOM".toByteArray()) +
        field(2, byteArrayOf(8, 2) + field(2, "example.org".toByteArray())))
    private val ip = field(1, field(1, "CUSTOM".toByteArray()) +
        field(2, field(1, byteArrayOf(10, 1, 0, 0)) + byteArrayOf(16, 16)))

    @Test fun providerRulesUseDownloadedFilesAndSurviveReload() = runBlocking {
        val url = "https://assets.example/"
        val descriptor = """{"GlobalProxy":"true","DirectSites":["geosite:custom"],"ProxyIp":["geoip:custom"],
            "Geositeurl":"${url}sites","Geoipurl":"${url}ips"}"""
        val source = JsonObject(profile - "routing").toString()
        val doc = SubscriptionRoutingAssets.parse(source, header) { address, _ ->
            when (address) {
                url + "routing.json" -> descriptor.toByteArray()
                url + "sites" -> site
                url + "ips" -> ip
                else -> error("Unexpected fetch")
            }
        }
        val full = doc.profiles.single().fullProfile!!
        assertTrue(full.hasRoutingRules)
        val tables = doc.resources!!
        assertEquals("domain:example.org", tables["domain"]!!.jsonObject["custom"]!!.jsonArray.single().jsonPrimitive.content)
        assertEquals("10.1.0.0/16", tables["ip"]!!.jsonObject["custom"]!!.jsonArray.single().jsonPrimitive.content)
        assertEquals(FullProfileResources.id(tables), full.resourcesId)
    }

    @Test fun mappedIpv6NetworkKeepsItsIpv4Prefix() {
        val mapped = ByteArray(10) + byteArrayOf(-1, -1, 2, 16, 20, 0)
        val table = field(1, field(1, "CUSTOM".toByteArray()) + field(2, field(1, mapped) + byteArrayOf(16, 119)))
        assertEquals("2.16.20.0/23", SubscriptionGeoTable.decode(table, false, setOf("custom"))
            .getValue("custom").jsonArray.single().jsonPrimitive.content)
    }

    @Test fun missingOrDamagedGroupRejectsUpdate() {
        assertThrows(IllegalArgumentException::class.java) { SubscriptionGeoTable.decode(ip, false, setOf("absent")) }
        assertThrows(IllegalArgumentException::class.java) { SubscriptionGeoTable.decode(ip.copyOf(4), false, setOf("custom")) }
    }

    @Test fun noProviderRulesLeavesSmartAvailableWithoutFetching() = runBlocking {
        val full = SubscriptionRoutingAssets.parse(JsonObject(profile - "routing").toString(), null) { _, _ ->
            error("unexpected network access")
        }.profiles.single().fullProfile!!
        assertFalse(full.hasRoutingRules)
    }
}
