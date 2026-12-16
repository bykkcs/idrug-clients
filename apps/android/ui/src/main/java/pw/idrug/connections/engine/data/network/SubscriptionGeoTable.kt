package pw.idrug.connections.engine.data.network

import java.net.InetAddress
import java.nio.ByteBuffer
import java.nio.charset.StandardCharsets
import kotlinx.serialization.json.*

/** Read only the groups referenced by this subscription from V2Ray GeoIPList/GeoSiteList. */
internal object SubscriptionGeoTable {
    fun decode(bytes: ByteArray, domain: Boolean, needed: Set<String>): JsonObject {
        val groups = mutableMapOf<String, JsonArray>()
        var total = 0
        fields(ByteBuffer.wrap(bytes)) { tag, _, value ->
            if (tag == 1 && value != null) {
                var code = ""
                var inverse = false
                fields(value.duplicate()) { key, number, data ->
                    if (key == 1 && data != null) code = string(data, 64).lowercase()
                    if (!domain && key == 3 && number != null) inverse = number != 0
                }
                if (code in needed) {
                    require(!inverse && code !in groups)
                    groups[code] = buildJsonArray {
                        fields(value) { key, _, data ->
                            if (key == 2 && data != null) {
                                require(++total <= 100_000)
                                add(if (domain) domainEntry(data) else cidr(data))
                            }
                        }
                    }
                }
            }
        }
        require(groups.keys.containsAll(needed)) { "В геофайле отсутствует список из профиля" }
        return JsonObject(groups)
    }

    private fun domainEntry(input: ByteBuffer): String {
        var type = 0
        var name = ""
        fields(input) { key, number, bytes ->
            if (key == 1 && number != null) type = number
            if (key == 2 && bytes != null) name = string(bytes, 2040)
        }
        require(name.isNotBlank())
        return listOf("keyword:", "regexp:", "domain:", "full:").getOrNull(type)
            ?.plus(name) ?: error("Неизвестный тип домена")
    }

    private fun cidr(input: ByteBuffer): String {
        var ip: ByteArray? = null
        var prefix = 0
        fields(input) { key, number, bytes ->
            if (key == 1 && bytes != null) {
                require(bytes.remaining() in setOf(4, 16))
                ip = ByteArray(bytes.remaining()).also { bytes.get(it) }
            }
            if (key == 2 && number != null) prefix = number
        }
        val address = requireNotNull(ip)
        require(prefix in 0..address.size * 8)
        // Java and Xray both represent IPv4-mapped IPv6 addresses as IPv4.
        // Normalize the network bits before asking either runtime for a host address.
        for (i in address.indices) {
            val bits = (prefix - i * 8).coerceIn(0, 8)
            address[i] = (address[i].toInt() and (0xff shl (8 - bits))).toByte()
        }
        val normalized = InetAddress.getByAddress(address)
        val normalizedPrefix = prefix - 8 * (address.size - normalized.address.size)
        require(normalizedPrefix >= 0)
        return "${normalized.hostAddress}/$normalizedPrefix"
    }

    private fun string(bytes: ByteBuffer, limit: Int): String {
        require(bytes.remaining() <= limit)
        return StandardCharsets.UTF_8.newDecoder().decode(bytes).toString()
    }

    private fun number(input: ByteBuffer): Int {
        var value = 0
        for (shift in 0..28 step 7) {
            val byte = input.get().toInt() and 255
            require(shift < 28 || byte < 8)
            value = value or ((byte and 127) shl shift)
            if (byte < 128) return value
        }
        error("Некорректное число в геофайле")
    }

    private inline fun fields(input: ByteBuffer, visit: (Int, Int?, ByteBuffer?) -> Unit) {
        while (input.hasRemaining()) {
            val tag = number(input)
            require(tag ushr 3 != 0)
            when (tag and 7) {
                0 -> visit(tag ushr 3, number(input), null)
                2 -> {
                    val length = number(input)
                    require(length <= input.remaining())
                    val data = input.slice().apply { limit(length) }
                    input.position(input.position() + length)
                    visit(tag ushr 3, null, data)
                }
                1, 5 -> input.position(input.position() + if (tag and 7 == 1) 8 else 4)
                else -> error("Некорректный формат геофайла")
            }
        }
    }
}
