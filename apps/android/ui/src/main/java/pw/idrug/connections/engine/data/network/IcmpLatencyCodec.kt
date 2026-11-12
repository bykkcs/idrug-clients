package pw.idrug.connections.engine.data.network

/** Small allocation-bounded codec for Android datagram ICMP ping sockets. */
internal object IcmpLatencyCodec {
    private const val PAYLOAD_BYTES = 24

    fun echoRequest(ipv4: Boolean, marker: Long = System.nanoTime()): ByteArray {
        val request = ByteArray(PAYLOAD_BYTES)
        request[0] = if (ipv4) 8 else 128.toByte()
        request[1] = 0
        for (index in 0 until 8) {
            request[8 + index] = (marker ushr (index * 8)).toByte()
        }
        if (ipv4) {
            val checksum = checksum(request)
            request[2] = (checksum ushr 8).toByte()
            request[3] = checksum.toByte()
        }
        return request
    }

    fun isEchoReply(response: ByteArray, length: Int, ipv4: Boolean): Boolean {
        if (length < 8 || length > response.size) return false
        val version = (response[0].toInt() ushr 4) and 0x0F
        val offset = when (version) {
            4 -> (response[0].toInt() and 0x0F) * 4
            6 -> 40
            else -> 0
        }
        if (offset + 8 > length) return false
        val expected = if (ipv4) 0 else 129
        return response[offset].toInt() and 0xFF == expected
    }

    internal fun checksum(bytes: ByteArray): Int {
        var sum = 0L
        var index = 0
        while (index + 1 < bytes.size) {
            sum += (((bytes[index].toInt() and 0xFF) shl 8) or
                (bytes[index + 1].toInt() and 0xFF)).toLong()
            index += 2
        }
        if (index < bytes.size) sum += (bytes[index].toInt() and 0xFF).toLong() shl 8
        while (sum ushr 16 != 0L) sum = (sum and 0xFFFF) + (sum ushr 16)
        return sum.toInt().inv() and 0xFFFF
    }
}
