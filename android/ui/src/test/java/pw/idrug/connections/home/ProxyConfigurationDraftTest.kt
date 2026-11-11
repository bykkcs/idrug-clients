package pw.idrug.connections.home

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import pw.idrug.connections.engine.data.model.AmneziaWgConfigSupport
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.model.RealityConfiguration
import pw.idrug.connections.engine.data.model.TlsFingerprint
import pw.idrug.connections.engine.util.toBase64Url
import java.util.UUID

class ProxyConfigurationDraftTest {
    @Test
    fun `validation blocks invalid uuid port public key and short id`() {
        val draft = ProxyConfigurationDraft.from(vlessReality()).copy(
            port = "70000",
            uuid = "not-a-uuid",
            realityPublicKey = "bad",
            realityShortId = "abc"
        )

        val errors = draft.validate()

        assertEquals("port", errors[ProxyConfigurationField.PORT])
        assertEquals("uuid", errors[ProxyConfigurationField.UUID])
        assertEquals("public_key", errors[ProxyConfigurationField.REALITY_PUBLIC_KEY])
        assertEquals("hex", errors[ProxyConfigurationField.REALITY_SHORT_ID])
    }

    @Test
    fun `editing configuration preserves id`() {
        val original = vlessReality()
        val updated = ProxyConfigurationDraft.from(original)
            .copy(name = "Edited", address = "edited.example")
            .build(original)

        assertEquals(original.id, updated.id)
        assertEquals("Edited", updated.name)
        assertEquals("edited.example", updated.serverAddress)
    }

    @Test
    fun `editing one variant does not damage other variants`() {
        val first = vlessReality(id = "00000000-0000-0000-0000-000000000101", transport = "tcp")
        val second = vlessReality(id = "00000000-0000-0000-0000-000000000102", transport = "xhttp")
        val updated = ProxyConfigurationDraft.from(first).copy(name = "Edited TCP").build(first)
        val merged = listOf(first, second).map { if (it.id == updated.id) updated else it }

        assertEquals("Edited TCP", merged[0].name)
        assertEquals(second, merged[1])
    }

    @Test
    fun `selected variant updates by stable id`() {
        val selected = vlessReality(id = "00000000-0000-0000-0000-000000000111")
        val updated = ProxyConfigurationDraft.from(selected).copy(name = "Selected edited").build(selected)
        val nextSelected = if (selected.id == updated.id) updated else selected

        assertEquals("Selected edited", nextSelected.name)
        assertEquals(selected.id, nextSelected.id)
    }

    @Test
    fun `routing key survives configuration edit`() {
        val original = vlessReality()
        val location = groupLocations(
            groups = listOf(StoredProfileGroup("profile-a", listOf(original), original)),
            selectedLocationId = "profile-a::vless:germany",
            runningProfileName = null,
            activeConfigurationId = null,
            locale = java.util.Locale.ENGLISH
        ).single().locations.single()
        val updated = ProxyConfigurationDraft.from(original).copy(name = "Germany edited").build(original)
        val editedLocation = groupLocations(
            groups = listOf(StoredProfileGroup("profile-a", listOf(updated), updated)),
            selectedLocationId = location.id,
            runningProfileName = null,
            activeConfigurationId = null,
            locale = java.util.Locale.ENGLISH
        ).single().locations.single()

        assertEquals(location.routingKey, editedLocation.routingKey)
    }

    @Test
    fun `selected location restores after state recreation`() {
        val profile = vlessReality()
        val locationId = "profile-a::vless:germany"

        val restored = groupLocations(
            groups = listOf(StoredProfileGroup("profile-a", listOf(profile), profile)),
            selectedLocationId = locationId,
            runningProfileName = null,
            activeConfigurationId = null,
            locale = java.util.Locale.ENGLISH
        ).single().locations.single()

        assertTrue(restored.selected)
        assertEquals(locationId, restored.id)
    }

    @Test
    fun `valid vless reality draft passes validation`() {
        val errors = ProxyConfigurationDraft.from(vlessReality()).validate()

        assertTrue(errors.isEmpty())
    }

    @Test
    fun `amnezia draft validates only name and raw config`() {
        val original = amneziaWg()
        val draft = ProxyConfigurationDraft.from(original).copy(
            address = "",
            port = "not-a-port",
            uuid = "not-a-uuid"
        )

        assertTrue(draft.validate(AWG_CONFIG).isEmpty())
        assertEquals(
            "required",
            draft.validate("")[ProxyConfigurationField.AMNEZIA_WG_CONFIG]
        )
        assertEquals(
            "awg_config",
            draft.validate("[Interface]\nPrivateKey = broken")[ProxyConfigurationField.AMNEZIA_WG_CONFIG]
        )
    }

    @Test
    fun `amnezia config edit derives endpoint and preserves stable identity`() {
        val original = amneziaWg()
        val editedConfig = AWG_CONFIG.replace(
            "Endpoint = vpn.example.com:51820",
            "Endpoint = changed.example.com:443"
        )

        val updated = ProxyConfigurationDraft.from(original)
            .copy(name = "Edited AWG")
            .build(original, editedConfig)

        assertEquals(original.id, updated.id)
        assertEquals(original.uuid, updated.uuid)
        assertEquals("Edited AWG", updated.name)
        assertEquals("changed.example.com", updated.serverAddress)
        assertEquals(443, updated.serverPort.toInt())
        assertEquals(editedConfig, updated.amneziaWgConfig)
    }

    private fun vlessReality(
        id: String = "00000000-0000-0000-0000-000000000100",
        transport: String = "tcp"
    ): ProxyConfiguration {
        val publicKey = ByteArray(32) { it.toByte() }
        return ProxyConfiguration(
            id = UUID.fromString(id),
            name = "Germany $transport Reality",
            serverAddress = "vpn.example",
            serverPort = 443u,
            uuid = UUID.fromString("10000000-0000-0000-0000-000000000000"),
            encryption = "none",
            transport = transport,
            security = "reality",
            reality = RealityConfiguration(
                serverName = "sni.example",
                publicKey = publicKey,
                shortId = byteArrayOf(0x0a, 0x0b),
                fingerprint = TlsFingerprint.CHROME_133
            )
        ).let { configuration ->
            if (transport == "xhttp") {
                ProxyConfigurationDraft.from(configuration)
                    .copy(realityPublicKey = publicKey.toBase64Url(), transport = "xhttp")
                    .build(configuration)
            } else {
                configuration
            }
        }
    }

    private fun amneziaWg(): ProxyConfiguration =
        AmneziaWgConfigSupport.fromConfig(AWG_CONFIG, "AWG").copy(
            id = UUID.fromString("00000000-0000-0000-0000-000000000200"),
            uuid = UUID.fromString("20000000-0000-0000-0000-000000000000")
        )

    private companion object {
        val AWG_CONFIG = """
            [Interface]
            Address = 10.8.0.2/32
            PrivateKey = AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=
            Jc = 4
            Jmin = 40
            Jmax = 70
            S1 = 15
            S2 = 20
            H1 = 123456
            H2 = 654321

            [Peer]
            PublicKey = ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=
            AllowedIPs = 0.0.0.0/0
            Endpoint = vpn.example.com:51820
        """.trimIndent()
    }
}
