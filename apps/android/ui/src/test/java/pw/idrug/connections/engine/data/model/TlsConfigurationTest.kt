package pw.idrug.connections.engine.data.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TlsConfigurationTest {
    @Test
    fun `standard fingerprint aliases preserve their browser family`() {
        assertEquals(TlsFingerprint.CHROME_133, TlsFingerprint.fromRaw("chrome"))
        assertEquals(TlsFingerprint.FIREFOX_148, TlsFingerprint.fromRaw("firefox"))
        assertEquals(TlsFingerprint.SAFARI_26, TlsFingerprint.fromRaw("safari"))
        assertEquals(TlsFingerprint.IOS_14, TlsFingerprint.fromRaw("ios"))
        assertEquals(TlsFingerprint.EDGE_85, TlsFingerprint.fromRaw("edge"))
        assertEquals(TlsFingerprint.RANDOM, TlsFingerprint.fromRaw("randomized"))
    }

    @Test
    fun `missing and unknown fingerprints use firefox instead of chrome`() {
        val tls = TlsConfiguration.parse(mapOf("security" to "tls"), "vpn.example")
        val reality = RealityConfiguration.parse(
            mapOf(
                "security" to "reality",
                "sni" to "sni.example",
                "pbk" to java.util.Base64.getUrlEncoder().withoutPadding()
                    .encodeToString(ByteArray(32))
            )
        )

        assertEquals(TlsFingerprint.FIREFOX_148, requireNotNull(tls).fingerprint)
        assertEquals(TlsFingerprint.FIREFOX_148, requireNotNull(reality).fingerprint)
        assertEquals(TlsFingerprint.FIREFOX_148, TlsFingerprint.fromRaw("future-browser"))
    }

    @Test
    fun `secure validation remains default`() {
        val tls = TlsConfiguration.parse(mapOf("security" to "tls"), "vpn.example")

        assertFalse(requireNotNull(tls).allowInsecure)
    }

    @Test
    fun `standard allowInsecure flag is preserved`() {
        val tls = TlsConfiguration.parse(
            mapOf("security" to "tls", "allowInsecure" to "1"),
            "vpn.example"
        )

        assertTrue(requireNotNull(tls).allowInsecure)
    }

    @Test
    fun `common insecure aliases are accepted`() {
        val snakeCase = TlsConfiguration.parse(
            mapOf("security" to "tls", "allow_insecure" to "true"),
            "vpn.example"
        )
        val shortAlias = TlsConfiguration.parse(
            mapOf("security" to "tls", "insecure" to "TRUE"),
            "vpn.example"
        )

        assertTrue(requireNotNull(snakeCase).allowInsecure)
        assertTrue(requireNotNull(shortAlias).allowInsecure)
    }

    @Test
    fun `vless import preserves per-profile insecure mode`() {
        val config = ProxyConfiguration.fromUrl(
            "vless://11111111-1111-1111-1111-111111111111@vpn.example:443" +
                "?security=tls&type=tcp&allowInsecure=1#VLESS"
        )

        assertTrue(requireNotNull(config.tls).allowInsecure)
    }

    @Test
    fun `trojan import preserves per-profile insecure mode`() {
        val config = ProxyConfiguration.fromUrl(
            "trojan://password@vpn.example:443?allow_insecure=true#Trojan"
        )

        assertTrue(requireNotNull(config.trojanTls).allowInsecure)
    }
}
