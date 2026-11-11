package pw.idrug.connections.engine.data.network

/** Bound Binder payloads and native memory independently of subscription size. */
internal object ProbeBatchLimits {
    const val MAX_CONFIG_BYTES = 200_000
    const val MAX_BATCH_BYTES = 400_000
    const val MAX_CONFIGS = 32
    const val HTTP_TIMEOUT_SECONDS = 4L

    fun partitions(sizes: List<Int>): List<List<Int>> {
        require(sizes.all { it in 1..MAX_CONFIG_BYTES })
        val batches = mutableListOf<List<Int>>()
        var batch = mutableListOf<Int>()
        var bytes = 2
        sizes.forEachIndexed { index, size ->
            if (batch.size == MAX_CONFIGS || bytes + size + 1 > MAX_BATCH_BYTES) {
                batches += batch
                batch = mutableListOf()
                bytes = 2
            }
            batch += index
            bytes += size + 1
        }
        if (batch.isNotEmpty()) batches += batch
        return batches
    }

    fun deadlineMillis(xray: Int, awg: Int): Long =
        10_000L + ((xray + 7) / 8) * 4_000L + awg * 8_000L
}
