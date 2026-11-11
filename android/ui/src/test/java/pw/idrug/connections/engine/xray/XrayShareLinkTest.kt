package pw.idrug.connections.engine.xray

import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.model.RealityConfiguration
import pw.idrug.connections.engine.data.model.TlsFingerprint

class XrayShareLinkTest {
    @Test
    fun `generic firefox subscription fingerprint reaches libXray as firefox`() {
        val config = ProxyConfiguration.fromUrl(
            "vless://00000000-0000-0000-0000-000000000001@edge.example:443" +
                "?encryption=none&security=reality&type=tcp&sni=www.cloudflare.com" +
                "&pbk=${java.util.Base64.getUrlEncoder().withoutPadding().encodeToString(ByteArray(32))}" +
                "&sid=01020304&fp=firefox#Reality"
        )

        assertEquals(TlsFingerprint.FIREFOX_148, requireNotNull(config.reality).fingerprint)
        assertTrue(config.toXrayShareLink().contains("fp=hellofirefox_148"))
        assertFalse(config.toXrayShareLink().contains("hellochrome"))
    }

    @Test
    fun `retains hostname for selected network resolution and all address fallback`() {
        val link = configuration().copy(serverManagedRouting = true).toXrayShareLink()

        assertTrue(link.startsWith("vless://00000000-0000-0000-0000-000000000001@edge.example:443"))
        assertTrue(link.contains("sni=www.cloudflare.com"))
        assertTrue(link.contains("fp=randomized"))
        assertFalse(link.contains("192.0.2.10"))
        assertFalse(link.contains("idrugRouting"))
    }

    @Test(expected = IllegalArgumentException::class)
    fun `rejects profile chains instead of silently changing their behavior`() {
        val base = configuration()
        base.copy(chain = listOf(base.copy(id = UUID.randomUUID()))).toXrayShareLink()
    }

    @Test
    fun `encodes socks credentials in pinned libXray legacy format`() {
        val link = configuration().copy(
            name = "AWG bridge",
            serverAddress = "127.17.23.29",
            serverPort = 1080u,
            resolvedIP = "127.17.23.29",
            outboundProtocol = OutboundProtocol.SOCKS5,
            socks5Username = "test-user",
            socks5Password = "test-password",
            security = "none",
            reality = null
        ).toXrayShareLink()

        assertEquals(
            "socks://dGVzdC11c2VyOnRlc3QtcGFzc3dvcmQ=@127.17.23.29:1080#AWG%20bridge",
            link
        )
        assertFalse(link.contains("test-user:test-password"))
    }

    private fun configuration() = ProxyConfiguration(
        name = "Reality",
        serverAddress = "edge.example",
        serverPort = 443u,
        resolvedIP = "192.0.2.10",
        uuid = UUID.fromString("00000000-0000-0000-0000-000000000001"),
        encryption = "none",
        security = "reality",
        reality = RealityConfiguration(
            serverName = "www.cloudflare.com",
            publicKey = ByteArray(32) { it.toByte() },
            shortId = byteArrayOf(1, 2, 3, 4),
            fingerprint = TlsFingerprint.RANDOM
        )
    )
}
