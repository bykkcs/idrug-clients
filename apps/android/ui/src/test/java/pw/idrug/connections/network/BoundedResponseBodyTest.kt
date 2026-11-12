package pw.idrug.connections.network

import okhttp3.MediaType
import okhttp3.ResponseBody
import okhttp3.ResponseBody.Companion.toResponseBody
import okio.Buffer
import okio.BufferedSource
import org.junit.Assert.assertArrayEquals
import org.junit.Test

class BoundedResponseBodyTest {
    @Test
    fun `response at limit is accepted`() {
        val payload = ByteArray(32) { it.toByte() }

        assertArrayEquals(payload, payload.toResponseBody().readBytesLimited(payload.size))
    }

    @Test(expected = IllegalArgumentException::class)
    fun `declared oversized response is rejected`() {
        ByteArray(33).toResponseBody().readBytesLimited(32)
    }

    @Test(expected = IllegalArgumentException::class)
    fun `chunked oversized response is rejected while streaming`() {
        unknownLengthBody(ByteArray(33)).readBytesLimited(32)
    }

    private fun unknownLengthBody(payload: ByteArray): ResponseBody = object : ResponseBody() {
        override fun contentType(): MediaType? = null
        override fun contentLength(): Long = -1L
        override fun source(): BufferedSource = Buffer().write(payload)
    }
}
