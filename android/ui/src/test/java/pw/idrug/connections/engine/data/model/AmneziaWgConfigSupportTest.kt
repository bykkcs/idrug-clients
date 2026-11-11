package pw.idrug.connections.engine.data.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.assertThrows
import org.junit.Test

class AmneziaWgConfigSupportTest {
    @Test fun backgroundKeepaliveReachesNativeConfigWithoutChangingStoredProfile() {
        val raw = AWG_31_INTERFACE_CONFIG.lineSequence()
            .filterNot { it.trim().startsWith("PersistentKeepalive", ignoreCase = true) }.joinToString("\n")
        val normalized = AmneziaWgConfigSupport.withBackgroundKeepalive(raw)
        val parsed = AmneziaWgConfigSupport.parseForEngine(normalized)
        assertTrue(parsed.peers.single().toAwgUserspaceString().contains("persistent_keepalive_interval=25"))
        assertEquals(normalized, AmneziaWgConfigSupport.withBackgroundKeepalive(normalized))
        assertTrue(!raw.contains("PersistentKeepalive"))
    }

    @Test fun backgroundKeepalivePreservesExplicitDisableAndIndependentPeers() {
        val raw = "[Peer]\nEndpoint = one.test:443\nPersistentKeepalive = 0\n" +
            "[Peer]\nEndpoint = two.test:443\nPersistentKeepalive = 47\n" +
            "[Peer]\nEndpoint = three.test:443\n[Peer]\nAllowedIPs = 10.0.0.0/8\n"
        val normalized = AmneziaWgConfigSupport.withBackgroundKeepalive(raw)
        assertTrue(normalized.contains("PersistentKeepalive = 0"))
        assertTrue(normalized.contains("PersistentKeepalive = 47"))
        assertEquals(1, Regex("PersistentKeepalive = 25").findAll(normalized).count())
    }

    @Test fun lanOnlyConfigurationIsNotAnInternetFailoverReserve() {
        assertTrue(AmneziaWgConfigSupport.hasInternetRoute(AWG_31_INTERFACE_CONFIG))
        assertEquals(false, AmneziaWgConfigSupport.hasInternetRoute(
            AWG_31_INTERFACE_CONFIG.replace("0.0.0.0/0, ::/0", "10.0.0.0/8")))
    }

    @Test fun endpointBootstrapUsesSuppliedPhysicalResolverAndKeepsIpv6Brackets() {
        val hosts = mutableListOf<String>()
        val raw = "[Peer]\nEndpoint = vpn.example:443 # comment\nEndpoint = [2001:db8::1]:51820\n"
        val resolved = AmneziaWgConfigSupport.resolveEndpoints(raw) { host ->
            hosts += host
            "2001:db8::2"
        }
        assertEquals(listOf("vpn.example", "2001:db8::1"), hosts)
        assertTrue(resolved.contains("Endpoint = [2001:db8::2]:443"))
        assertTrue(resolved.contains("Endpoint = [2001:db8::2]:51820"))
    }

    @Test fun endpointBootstrapCannotSilentlyUseDefaultDnsOnFailure() {
        assertThrows(java.net.UnknownHostException::class.java) {
            AmneziaWgConfigSupport.resolveEndpoints("Endpoint = vpn.example:443") {
                throw java.net.UnknownHostException()
            }
        }
    }

    @Test
    fun interfaceStyleAmneziaWg31ConfigParsesForNativeEngine() {
        val parsed = AmneziaWgConfigSupport.parseForEngine(AWG_31_INTERFACE_CONFIG)
        val userspace = buildString {
            append(parsed.getInterface().toAwgUserspaceString())
            append("replace_peers=true\n")
            parsed.peers.forEach { append(it.toAwgUserspaceString()) }
        }

        assertEquals(1, parsed.peers.size)
        assertTrue(userspace.contains("endpoint=192.0.2.10:443"))
        assertTrue(userspace.contains("jc=5"))
        assertTrue(userspace.contains("header_protection_key="))
    }

    @Test
    fun oversizedConfigFailsBeforeNormalizationOrParsing() {
        val oversized = "x".repeat(AmneziaWgConfigSupport.MAX_RAW_CONFIG_CHARS + 1)

        val failure = assertThrows(ProxyError.InvalidUrl::class.java) {
            AmneziaWgConfigSupport.parseForEngine(oversized)
        }

        assertEquals(
            "Invalid URL: AmneziaWG configuration exceeds the size limit",
            failure.message
        )
    }

    private companion object {
        val AWG_31_INTERFACE_CONFIG = """
            [Interface]
            Address = 10.66.66.2/32
            DNS = 1.1.1.1, 8.8.8.8
            PrivateKey = AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=
            MTU = 1280
            Jc = 5
            Jmin = 10
            Jmax = 50
            S1 = 76
            S2 = 47
            S3 = 76
            S4 = 47
            H1 = 1
            H2 = 2
            H3 = 3
            H4 = 4
            HeaderProtectionKey = AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=
            ContentPaddingAddition = 10-100
            RekeyAfterTime = 120-180
            RekeyTimeout = 5
            RejectAfterTime = 300
            KeepaliveTimeout = 15-25
            MaxHandshakeAttempts = 5
            RandomTrailers = on
            DisableCookies = on

            [Peer]
            PublicKey = ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=
            AllowedIPs = 0.0.0.0/0, ::/0
            Endpoint = 192.0.2.10:443
            PersistentKeepalive = 30
        """.trimIndent()
    }
}
