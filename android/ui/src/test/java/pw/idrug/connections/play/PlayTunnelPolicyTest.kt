package pw.idrug.connections.play

import java.util.UUID
import org.junit.Assert.*
import org.junit.Test
import pw.idrug.connections.engine.data.model.*

class PlayTunnelPolicyTest {
    private val plain = ProxyConfiguration(
        name = "test", serverAddress = "example.com", serverPort = 443u,
        uuid = UUID.randomUUID(), encryption = "none"
    )
    private val secure = plain.copy(security = "tls", tls = TlsConfiguration(serverName = "example.com"))

    @Test fun plainVlessAndUnverifiedTlsAreRejected() {
        assertFalse(PlayTunnelPolicy.accepts(plain))
        assertFalse(PlayTunnelPolicy.accepts(secure.copy(tls = secure.tls!!.copy(allowInsecure = true))))
        assertTrue(PlayTunnelPolicy.accepts(secure))
    }

    @Test fun externalSocksIsNotConfusedWithInternalEncryptedBridge() {
        assertFalse(PlayTunnelPolicy.accepts(plain.copy(outboundProtocol = OutboundProtocol.SOCKS5)))
        assertTrue(PlayTunnelPolicy.accepts(plain.copy(outboundProtocol = OutboundProtocol.AMNEZIA_WG, amneziaWgConfig = "config")))
        assertFalse(PlayTunnelPolicy.accepts(plain.copy(outboundProtocol = OutboundProtocol.AMNEZIA_WG)))
    }

    @Test fun insecureChainMemberIsRejected() {
        assertFalse(PlayTunnelPolicy.accepts(secure.copy(chain = listOf(plain))))
        assertTrue(PlayTunnelPolicy.accepts(secure.copy(chain = listOf(secure))))
    }

    @Test fun shadowsocksRequiresAuthenticatedCipher() {
        assertTrue(PlayTunnelPolicy.accepts(plain.copy(outboundProtocol = OutboundProtocol.SHADOWSOCKS, ssMethod = "aes-256-gcm")))
        listOf(null, "none", "rc4-md5", "aes-128-cfb").forEach {
            assertFalse(PlayTunnelPolicy.accepts(plain.copy(outboundProtocol = OutboundProtocol.SHADOWSOCKS, ssMethod = it)))
        }
    }
}
