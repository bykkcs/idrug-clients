package pw.idrug.connections.engine.data.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class XHttpConfigurationTest {
    @Test
    fun parsesTimewebCurrentXrayRangesAndSessionId() {
        val proxy = ProxyConfiguration.fromUrl(TIMEWEB_URI)
        val xhttp = requireNotNull(proxy.xhttp)

        assertEquals("wl.idrug.pw", xhttp.host)
        assertEquals("/x/", xhttp.normalizedPath)
        assertEquals(4, xhttp.xPaddingBytesFrom)
        assertEquals(8, xhttp.xPaddingBytesTo)
        assertEquals(XHttpPlacement.HEADER, xhttp.xPaddingPlacement)
        assertEquals("Base62", xhttp.sessionIDTable)
        assertEquals(8, xhttp.sessionIDLengthFrom)
        assertEquals(8, xhttp.sessionIDLengthTo)
        repeat(100) {
            assertTrue(xhttp.generateSessionId().matches(Regex("[0-9A-Za-z]{8}")))
        }
    }

    @Test
    fun parsesYandexGetHeaderPayloadAndRoundTripsExtra() {
        val proxy = ProxyConfiguration.fromUrl(YANDEX_URI)
        val xhttp = requireNotNull(proxy.xhttp)

        assertEquals("GET", xhttp.uplinkHTTPMethod)
        assertEquals(XHttpPlacement.HEADER, xhttp.uplinkDataPlacement)
        assertEquals("X-Data", xhttp.uplinkDataKey)
        assertEquals(500, xhttp.uplinkChunkSizeFrom)
        assertEquals(1000, xhttp.uplinkChunkSize)

        val reparsed = requireNotNull(ProxyConfiguration.fromUrl(proxy.toUrl()).xhttp)
        assertEquals(xhttp.uplinkHTTPMethod, reparsed.uplinkHTTPMethod)
        assertEquals(xhttp.uplinkDataPlacement, reparsed.uplinkDataPlacement)
        assertEquals(xhttp.uplinkChunkSizeFrom, reparsed.uplinkChunkSizeFrom)
        assertEquals(xhttp.uplinkChunkSize, reparsed.uplinkChunkSize)
        assertEquals(xhttp.sessionIDTable, reparsed.sessionIDTable)
        assertEquals(xhttp.sessionIDLengthFrom, reparsed.sessionIDLengthFrom)
    }

    @Test
    fun acceptsObjectNumberAndStringRangeForms() {
        val config = XHttpConfiguration.fromExtraJson(
            "example.com", "/x", XHttpMode.PACKET_UP,
            """{"xPaddingBytes":{"from":2,"to":7},"sessionIDLength":8,"uplinkChunkSize":"500-1000"}"""
        )

        assertEquals(2, config.xPaddingBytesFrom)
        assertEquals(7, config.xPaddingBytesTo)
        assertEquals(8, config.sessionIDLengthFrom)
        assertEquals(8, config.sessionIDLengthTo)
        assertEquals(500, config.uplinkChunkSizeFrom)
        assertEquals(1000, config.uplinkChunkSize)
    }

    private companion object {
        const val TIMEWEB_URI = "vless://7b5e8cda-4d77-4f2e-b166-b401e9c995aa@wl.idrug.pw:443?encryption=none&security=tls&sni=wl.idrug.pw&fp=chrome&alpn=h2&type=xhttp&host=wl.idrug.pw&path=%2Fx&mode=packet-up&extra=%7B%22xPaddingObfsMode%22%3Atrue%2C%22xPaddingBytes%22%3A%224-8%22%2C%22xPaddingPlacement%22%3A%22header%22%2C%22xPaddingHeader%22%3A%22X-Pad%22%2C%22sessionIDTable%22%3A%22Base62%22%2C%22sessionIDLength%22%3A%228-8%22%2C%22scMaxEachPostBytes%22%3A1000000%2C%22scMinPostsIntervalMs%22%3A30%7D#Timeweb-CDN-XHTTP-Lab"
        const val YANDEX_URI = "vless://dd77fa22-eb97-4585-9da8-8e96dd76a351@ya.idrug.pw:443?encryption=none&security=tls&sni=ya.idrug.pw&fp=chrome&alpn=h2&type=xhttp&host=ya.idrug.pw&path=%2Fy&mode=packet-up&extra=%7B%22uplinkHTTPMethod%22%3A%22GET%22%2C%22uplinkDataPlacement%22%3A%22header%22%2C%22uplinkDataKey%22%3A%22X-Data%22%2C%22uplinkChunkSize%22%3A%22500-1000%22%2C%22xPaddingObfsMode%22%3Atrue%2C%22xPaddingBytes%22%3A%224-8%22%2C%22xPaddingPlacement%22%3A%22header%22%2C%22xPaddingHeader%22%3A%22X-Pad%22%2C%22sessionIDTable%22%3A%22Base62%22%2C%22sessionIDLength%22%3A%228-8%22%2C%22scMaxEachPostBytes%22%3A1000000%2C%22scMinPostsIntervalMs%22%3A30%7D#Yandex-CDN-XHTTP-Lab"
    }
}
