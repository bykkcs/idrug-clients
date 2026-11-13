package pw.idrug.connections.engine.fullprofile

import java.util.UUID
import kotlinx.serialization.json.*
import org.junit.Assert.*
import org.junit.Test
import pw.idrug.connections.connection.normalizeRoutingMetadata
import pw.idrug.connections.engine.data.model.*

class LocationClassifierTest {
    private fun profile(name: String) = ProxyConfiguration(name = name, serverAddress = "192.0.2.1",
        serverPort = 443u, uuid = UUID.fromString("73c05d91-fdaf-4676-a285-d1659dfed146"), encryption = "none")

    private fun full(name: String, kind: String? = null, version: Int = 1, automatic: Boolean = false): ProxyConfiguration {
        val raw = buildJsonObject {
            put("remarks", name); put("inbounds", JsonArray(emptyList()))
            putJsonArray("outbounds") { add(buildJsonObject {
                put("tag", "proxy"); put("protocol", "vless")
                putJsonObject("settings") { putJsonArray("vnext") { add(buildJsonObject {
                    put("address", "192.0.2.1"); put("port", 443)
                    putJsonArray("users") { add(buildJsonObject { put("id", "73c05d91-fdaf-4676-a285-d1659dfed146") }) }
                }) } }
            }) }
            if (automatic) putJsonObject("routing") { putJsonArray("balancers") { add(buildJsonObject { put("tag", "auto") }) } }
            if (kind != null) putJsonObject("meta") { putJsonObject("idrug") {
                put("schemaVersion", version); put("locationKind", kind)
            } }
        }
        return FullProxyProfile.fromJson(raw)
    }

    @Test fun legacyBrainAndRecommendedLabelAreAUnion() {
        for (name in listOf("🇩🇪 🧠 Германия", "🧠 🛟 Smart · резерв", "🏳️ 🧠 Белые списки"))
            assertEquals(LocationKind.SMART, LocationClassifier.kind(profile(name)))
        for (name in listOf("Лучший для вас", "🇪🇺 🧠 Лучший для вас", "Best for you", "🇪🇺 BEST FOR YOU | iDrug"))
            assertEquals(LocationKind.AUTO, LocationClassifier.kind(profile(name)))
    }

    @Test fun arbitraryVlessRoutingAndBalancersNeverConferSmartPresentation() {
        for (name in listOf("🇩🇪 🍏 Германия", "Germany", "Smartphone network", "🔀 Generic balancer", "Best for your office")) {
            assertEquals(LocationKind.STANDARD, LocationClassifier.kind(profile(name).copy(serverManagedRouting = true)))
            assertEquals(LocationKind.STANDARD, LocationClassifier.kind(full(name, automatic = true)))
        }
    }

    @Test fun explicitKindOverridesBrainAndIsIndependentOfRoutingCapability() {
        assertEquals(LocationKind.STANDARD, LocationClassifier.kind(full("🧠 Лучший для вас", "standard")))
        assertEquals(LocationKind.SMART, LocationClassifier.kind(full("Renamed", "smart")))
        assertEquals(LocationKind.AUTO, LocationClassifier.kind(full("Renamed", "auto")))
        val clientRouted = normalizeRoutingMetadata(listOf(profile("🧠 Germany").copy(serverManagedRouting = false))).single()
        assertEquals(false, clientRouted.serverManagedRouting)
        assertEquals(LocationKind.SMART, LocationClassifier.kind(clientRouted))
    }

    @Test fun unknownExplicitMetadataDoesNotGuessFromTheLabel() {
        assertEquals(LocationKind.STANDARD, LocationClassifier.kind(full("🧠 Germany", "new-future-kind")))
        assertEquals(LocationKind.STANDARD, LocationClassifier.kind(full("🧠 Germany", "smart", version = 2)))
    }

    @Test fun persistedFullJsonAndExplicitMetadataSurviveLoadingAndRefresh() {
        val initial = full("Named", "smart")
        val oldCache = initial.copy(locationKind = null)
        assertEquals(LocationKind.SMART, LocationClassifier.kind(oldCache))
        val roundTrip = Json.decodeFromString(ProxyConfiguration.serializer(),
            Json.encodeToString(ProxyConfiguration.serializer(), initial))
        assertEquals(LocationKind.SMART, roundTrip.locationKind)
        val updated = normalizeRoutingMetadata(listOf(full("🧠 Named", "standard")), listOf(initial)).single()
        assertEquals(LocationKind.STANDARD, LocationClassifier.kind(updated))
        assertTrue(updated.serverManagedRouting == true)
    }
}
