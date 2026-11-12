package pw.idrug.connections.engine.data.network

import org.junit.Assert.*
import org.junit.Test

class ProbeResultAccumulatorTest {
    @Test fun reportsTrafficBeforeSlowMembersCompleteAndOnlyImprovesLatency() {
        val results = ProbeResultAccumulator(5)
        assertEquals(80, results.accept(80))
        assertNull(results.accept(-1))
        assertEquals(35, results.accept(35))
        assertNull(results.accept(100))
        assertNull(results.accept(-1))
    }
    @Test fun onlyDeclaresFailureAfterAllMembersFail() {
        val results = ProbeResultAccumulator(3)
        assertNull(results.accept(-1))
        assertNull(results.accept(0))
        assertEquals(-1, results.accept(-1))
    }
}
