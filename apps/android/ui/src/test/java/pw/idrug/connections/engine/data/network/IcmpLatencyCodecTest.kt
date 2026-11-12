package pw.idrug.connections.engine.data.network

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class IcmpLatencyCodecTest {
    @Test
    fun `ipv4 echo request has a valid checksum`() {
        val request = IcmpLatencyCodec.echoRequest(ipv4 = true, marker = 42L)

        assertEquals(8, request[0].toInt() and 0xFF)
        assertEquals(0, IcmpLatencyCodec.checksum(request))
    }

    @Test
    fun `recognizes bare and ip wrapped echo replies`() {
        val bareIpv4 = ByteArray(8).apply { this[0] = 0 }
        val wrappedIpv4 = ByteArray(28).apply {
            this[0] = 0x45
            this[20] = 0
        }
        val bareIpv6 = ByteArray(8).apply { this[0] = 129.toByte() }

        assertTrue(IcmpLatencyCodec.isEchoReply(bareIpv4, bareIpv4.size, ipv4 = true))
        assertTrue(IcmpLatencyCodec.isEchoReply(wrappedIpv4, wrappedIpv4.size, ipv4 = true))
        assertTrue(IcmpLatencyCodec.isEchoReply(bareIpv6, bareIpv6.size, ipv4 = false))
        assertFalse(IcmpLatencyCodec.isEchoReply(bareIpv6, bareIpv6.size, ipv4 = true))
    }

    @Test
    fun `rejects truncated and unrelated packets`() {
        assertFalse(IcmpLatencyCodec.isEchoReply(ByteArray(7), 7, ipv4 = true))
        assertFalse(
            IcmpLatencyCodec.isEchoReply(
                ByteArray(8).apply { this[0] = 8 },
                8,
                ipv4 = true
            )
        )
    }
}
