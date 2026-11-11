package pw.idrug.connections.engine.data.network

import org.junit.Assert.*
import org.junit.Test

class ProbeBatchLimitsTest {
    @Test fun preservesEveryIndexAndBoundsBothMemoryAndBinderSize() {
        val sizes = List(100) { if (it % 7 == 0) 190_000 else 100 }
        val batches = ProbeBatchLimits.partitions(sizes)
        assertEquals(sizes.indices.toList(), batches.flatten())
        assertTrue(batches.all { it.size <= 32 && 2 + it.sumOf { i -> sizes[i] + 1 } <= 400_000 })
        assertEquals(listOf(32, 32, 1), ProbeBatchLimits.partitions(List(65) { 100 }).map { it.size })
        assertTrue(ProbeBatchLimits.partitions(emptyList()).isEmpty())
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsOversizedSingleConfig() { ProbeBatchLimits.partitions(listOf(200_001)) }

    @Test fun timeoutScalesByXrayWavesNotEachConfig() {
        assertEquals(14_000L, ProbeBatchLimits.deadlineMillis(8, 0))
        assertEquals(26_000L, ProbeBatchLimits.deadlineMillis(32, 0))
    }
}
