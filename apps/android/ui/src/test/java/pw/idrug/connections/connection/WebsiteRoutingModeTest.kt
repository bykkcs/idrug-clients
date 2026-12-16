package pw.idrug.connections.connection

import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.model.RealityConfiguration
import pw.idrug.connections.engine.data.model.TlsFingerprint

class WebsiteRoutingModeTest {
    @Test
    fun `saved user mode wins over temporary Smart override after restart`() {
        assertEquals(
            WebsiteRoutingMode.SMART,
            resolveUserWebsiteRoutingMode(
                storedUserMode = WebsiteRoutingMode.SMART.preferenceValue,
                legacyEffectiveMode = WebsiteRoutingMode.GLOBAL.preferenceValue
            )
        )
    }

    @Test
    fun `legacy effective mode migrates only when user mode is absent`() {
        assertEquals(
            WebsiteRoutingMode.GLOBAL,
            resolveUserWebsiteRoutingMode(
                storedUserMode = null,
                legacyEffectiveMode = WebsiteRoutingMode.GLOBAL.preferenceValue
            )
        )
        assertEquals(
            WebsiteRoutingMode.SMART,
            resolveUserWebsiteRoutingMode(null, "unsupported")
        )
    }

    @Test
    fun `server managed location preserves user smart routing choice`() {
        val saved = WebsiteRoutingMode.SMART

        assertEquals(
            WebsiteRoutingMode.SMART,
            effectiveWebsiteRoutingMode(saved, serverManaged = true)
        )
        assertEquals(WebsiteRoutingMode.SMART, saved)
        assertEquals(
            WebsiteRoutingMode.SMART,
            effectiveWebsiteRoutingMode(saved, serverManaged = false)
        )
        assertEquals(
            WebsiteRoutingMode.GLOBAL,
            effectiveWebsiteRoutingMode(WebsiteRoutingMode.GLOBAL, serverManaged = true)
        )
    }

    @Test
    fun `legacy Smart label is normalized once and runtime ignores names`() {
        assertFalse(configuration("🇷🇺 Smart | TCP").usesServerManagedRouting())
        val smart = normalizeRoutingMetadata(
            listOf(configuration("iDrug · СМАРТ Москва"))
        ).single()
        assertTrue(smart.usesServerManagedRouting())
        assertEquals("smart", smart.routingLocationKey)

        val brainBest = normalizeRoutingMetadata(
            listOf(configuration("🇪🇺 🧠 Лучший для вас"))
        ).single()
        assertTrue(brainBest.usesServerManagedRouting())

        val renamed = normalizeRoutingMetadata(
            profiles = listOf(configuration("Automatic routing")),
            previousProfiles = listOf(smart)
        ).single()
        assertTrue(renamed.usesServerManagedRouting())
        assertEquals(smart.id, renamed.id)

        assertFalse(configuration("🇩🇪 Germany | TCP").usesServerManagedRouting())
    }

    @Test
    fun `subscription can declare server routing independently from its label`() {
        val profile = ProxyConfiguration.fromUrl(
            "vless://00000000-0000-0000-0000-000000000001@example.com:443/" +
                "?security=none&idrugRouting=server#Automatic"
        )

        assertTrue(profile.usesServerManagedRouting())
        assertTrue(profile.toUrl().contains("idrugRouting=server"))
    }

    @Test
    fun `fingerprint correction preserves subscription profile identity`() {
        val old = configuration("Smart TCP").copy(
            transport = "tcp",
            security = "reality",
            reality = reality(TlsFingerprint.CHROME_133)
        )
        val refreshed = configuration("Smart TCP").copy(
            id = UUID.fromString("00000000-0000-0000-0000-000000000099"),
            transport = "tcp",
            security = "reality",
            reality = reality(TlsFingerprint.FIREFOX_148)
        )

        val normalized = normalizeRoutingMetadata(
            profiles = listOf(refreshed),
            previousProfiles = listOf(old)
        ).single()

        assertEquals(old.id, normalized.id)
        assertEquals(TlsFingerprint.FIREFOX_148, normalized.reality?.fingerprint)
    }

    @Test
    fun `per app selection is preserved for every tunnel type including Smart`() {
        val only = AppRoutingSettings(
            mode = AppRoutingMode.ONLY_SELECTED,
            selectedApplications = listOf("com.example.browser")
        ).toApplicationRoutingSelection()
        val except = AppRoutingSettings(
            mode = AppRoutingMode.EXCEPT_SELECTED,
            selectedApplications = listOf("com.example.bank")
        ).toApplicationRoutingSelection()

        assertEquals(listOf("com.example.browser"), only.allowed)
        assertTrue(only.disallowed.isEmpty())
        assertTrue(except.allowed.isEmpty())
        assertEquals(listOf("com.example.bank"), except.disallowed)
    }

    private fun configuration(name: String) = ProxyConfiguration(
        name = name,
        serverAddress = "example.com",
        serverPort = 443u,
        uuid = UUID.fromString("00000000-0000-0000-0000-000000000001"),
        encryption = "none"
    )

    private fun reality(fingerprint: TlsFingerprint) = RealityConfiguration(
        serverName = "sni.example",
        publicKey = ByteArray(32),
        shortId = byteArrayOf(1, 2, 3, 4),
        fingerprint = fingerprint
    )
}
