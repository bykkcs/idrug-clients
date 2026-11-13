package pw.idrug.connections.engine

/** A route installed on the Android VPN interface. */
internal data class TunnelRoute(val address: String, val prefixLength: Int)

/** Pure, unit-testable route policy shared by the VPN service. */
internal object TunnelRoutePolicy {
    val bypassIpv4Routes = listOf(
        TunnelRoute("127.0.0.0", 8),
        TunnelRoute("10.0.0.0", 8),
        TunnelRoute("172.16.0.0", 12),
        TunnelRoute("192.168.0.0", 16),
        TunnelRoute("100.64.0.0", 10),
        TunnelRoute("169.254.0.0", 16)
    )

    val tunneledIpv4Routes: List<TunnelRoute> by lazy {
        computeIpv4SplitRoutes(bypassIpv4Routes)
    }

    val tunneledIpv6Routes = listOf(
        TunnelRoute("::", 1),
        TunnelRoute("8000::", 2),
        TunnelRoute("c000::", 3),
        TunnelRoute("e000::", 4),
        TunnelRoute("f000::", 5),
        TunnelRoute("f800::", 6),
        TunnelRoute("fe00::", 9),
        TunnelRoute("fec0::", 10),
        TunnelRoute("ff00::", 8),
        // FakeIpPool emits fc00::/96. This specific route must override ULA bypass.
        TunnelRoute("fc00::", 96)
    )

    fun computeIpv4SplitRoutes(bypass: List<TunnelRoute>): List<TunnelRoute> {
        val ranges = bypass.map { it.toIpv4Range() }.sortedBy { it.first }
        val merged = mutableListOf<LongRange>()
        for (range in ranges) {
            val last = merged.lastOrNull()
            if (last != null && range.first <= last.last + 1) {
                merged[merged.lastIndex] = last.first..maxOf(last.last, range.last)
            } else {
                merged += range
            }
        }

        val routes = mutableListOf<TunnelRoute>()
        var cursor = 0L
        val publicEndExclusive = 0xE0000000L // multicast starts at 224.0.0.0
        for (range in merged) {
            if (range.first >= publicEndExclusive) break
            if (range.first > cursor) appendIpv4CidrRange(cursor, range.first - 1, routes)
            cursor = maxOf(cursor, range.last + 1)
        }
        if (cursor < publicEndExclusive) {
            appendIpv4CidrRange(cursor, publicEndExclusive - 1, routes)
        }
        return routes
    }

    fun containsIpv4(routes: List<TunnelRoute>, address: String): Boolean {
        val ip = ipv4ToLong(address)
        return routes.any { ip in it.toIpv4Range() }
    }

    private fun TunnelRoute.toIpv4Range(): LongRange {
        require(prefixLength in 0..32) { "Invalid IPv4 prefix: $prefixLength" }
        val ip = ipv4ToLong(address)
        val size = 1L shl (32 - prefixLength)
        return ip until ip + size
    }

    private fun ipv4ToLong(address: String): Long {
        val parts = address.split('.').map { it.toLong() }
        require(parts.size == 4 && parts.all { it in 0..255 }) { "Invalid IPv4: $address" }
        return (parts[0] shl 24) or (parts[1] shl 16) or (parts[2] shl 8) or parts[3]
    }

    private fun appendIpv4CidrRange(
        startInclusive: Long,
        endInclusive: Long,
        output: MutableList<TunnelRoute>
    ) {
        var start = startInclusive
        while (start <= endInclusive) {
            var hostBits = 32
            while (hostBits > 0) {
                val size = 1L shl hostBits
                if ((start and (size - 1)) == 0L && start + size - 1 <= endInclusive) break
                hostBits--
            }
            output += TunnelRoute(longToIpv4(start), 32 - hostBits)
            start += if (hostBits == 0) 1L else 1L shl hostBits
        }
    }

    private fun longToIpv4(ip: Long): String =
        "${(ip shr 24) and 0xFF}.${(ip shr 16) and 0xFF}.${(ip shr 8) and 0xFF}.${ip and 0xFF}"
}
