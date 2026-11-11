package pw.idrug.connections.engine.data.network

import java.util.Base64
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import pw.idrug.connections.engine.data.model.AmneziaWgConfigSupport
import pw.idrug.connections.engine.data.model.OutboundProtocol

class SubscriptionProfileParserTest {
    @Test
    fun parsesRawAmneziaWg31Config() {
        assertSame(awg31Config, SubscriptionProfileParser.decodeEnvelope(awg31Config))

        val profiles = SubscriptionProfileParser.parse(awg31Config)

        assertEquals(1, profiles.size)
        assertEquals(OutboundProtocol.AMNEZIA_WG, profiles.single().outboundProtocol)
        assertEquals("Test AWG", profiles.single().name)
        assertEquals("vpn.example.com", profiles.single().serverAddress)
        assertEquals(51820, profiles.single().serverPort.toInt())
    }

    @Test
    fun parsesOuterBase64RawConfig() {
        val encoded = Base64.getEncoder().encodeToString(awg31Config.toByteArray())

        assertEquals(1, SubscriptionProfileParser.parse(encoded).size)
    }

    @Test
    fun parsesWhitespaceWrappedOuterBase64Config() {
        val encoded = Base64.getUrlEncoder().withoutPadding()
            .encodeToString(awg31Config.toByteArray())
        val wrapped = encoded.chunked(37).joinToString(" \n\t")

        val decoded = SubscriptionProfileParser.decodeEnvelope(wrapped)

        assertEquals(awg31Config, decoded)
        assertEquals(1, SubscriptionProfileParser.parse(wrapped).size)
    }

    @Test
    fun parseDecodedDoesNotAttemptAnotherEnvelopeDecode() {
        val encoded = Base64.getEncoder().encodeToString(awg31Config.toByteArray())
        val decoded = SubscriptionProfileParser.decodeEnvelope(encoded)

        assertTrue(SubscriptionProfileParser.parseDecoded(encoded).isEmpty())
        assertEquals(1, SubscriptionProfileParser.parseDecoded(decoded).size)
    }

    @Test
    fun preservesMixedLineOrderAndDeduplicatesAwgConfigs() {
        val awgUrl = encodeAwg(awg31Config, "First")
        val vless = "vless://11111111-1111-1111-1111-111111111111@example.org:443/?security=none#VLESS"
        val parsed = SubscriptionProfileParser.parse("$vless\n$awgUrl\n$awgUrl")

        assertEquals(listOf(OutboundProtocol.VLESS, OutboundProtocol.AMNEZIA_WG), parsed.map { it.outboundProtocol })
        assertEquals("First", parsed[1].name)
    }

    @Test
    fun leavesRawShareLinkBodyUnchanged() {
        val raw = "  \nvless://11111111-1111-1111-1111-111111111111@example.org:443/?security=none#VLESS\n"

        assertSame(raw, SubscriptionProfileParser.decodeEnvelope(raw))
        assertEquals(1, SubscriptionProfileParser.parse(raw).size)
    }

    @Test
    fun parsesJsonContainerAndSkipsMalformedServer() {
        val escaped = awg31Config
            .replace("\\", "\\\\")
            .replace("\"", "\\\"")
            .replace("\n", "\\n")
        val body = """
            {
              "type": "amneziawg",
              "version": 1,
              "servers": [
                {"name": "JSON name", "config": "$escaped"},
                {"name": "Broken", "config": "not a config"}
              ]
            }
        """.trimIndent()

        val parsed = SubscriptionProfileParser.parse(body)

        assertEquals(1, parsed.size)
        assertEquals("JSON name", parsed.single().name)
    }

    @Test
    fun leavesWhitespacePrefixedRawJsonUnchanged() {
        val body = "  \n\t{\"type\":\"amneziawg\",\"servers\":[]}"

        assertSame(body, SubscriptionProfileParser.decodeEnvelope(body))
        assertTrue(SubscriptionProfileParser.parse(body).isEmpty())
    }

    @Test
    fun rejectsInvalidRawAndBase64Bodies() {
        val invalidRaw = "# not a subscription"
        val encodedInvalid = Base64.getEncoder()
            .encodeToString("not a subscription".toByteArray())

        assertSame(invalidRaw, SubscriptionProfileParser.decodeEnvelope(invalidRaw))
        assertSame(encodedInvalid, SubscriptionProfileParser.decodeEnvelope(encodedInvalid))
        assertTrue(SubscriptionProfileParser.parse(invalidRaw).isEmpty())
        assertTrue(SubscriptionProfileParser.parse(encodedInvalid).isEmpty())
        assertNull(AmneziaWgConfigSupport.decodeOuterBase64("{not-base64}"))
    }

    @Test
    fun normalizesDeviceHexKeysAndBooleanAliasesForEngine() {
        val parsed = AmneziaWgConfigSupport.parseForEngine(awg31Config)
        val userspace = parsed.toAwgUserspaceString()

        assertTrue(userspace.contains("header_protection_key=0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"))
        assertTrue(userspace.contains("random_trailers=1"))
        assertTrue(userspace.contains("disable_cookies=0"))
        assertTrue(userspace.contains("content_padding_addition=16-32"))
    }

    private fun encodeAwg(config: String, name: String): String {
        val payload = Base64.getUrlEncoder().withoutPadding().encodeToString(config.toByteArray())
        return "awg://$payload#$name"
    }

    private companion object {
        val awg31Config = """
            # Name = Test AWG
            [Interface]
            Address = 10.8.0.2/32
            DNS = 1.1.1.1
            PrivateKey = AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=

            [Device]
            HeaderProtectionKey = 0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20
            ContentPaddingAddition = 16-32
            RekeyAfterTime = 120-180
            RekeyTimeout = 5
            RejectAfterTime = 300
            KeepaliveTimeout = 15-25
            MaxHandshakeAttempts = 5
            RandomTrailers = enabled
            DisableCookies = disabled

            [Peer]
            PublicKey = ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=
            AllowedIPs = 0.0.0.0/0, ::/0
            Endpoint = vpn.example.com:51820
            PersistentKeepalive = 20-30
        """.trimIndent()
    }
}
