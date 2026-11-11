package pw.idrug.connections.engine.data.network

import org.junit.Assert.assertEquals
import org.junit.Test

class ProbeLatencyTest {
    @Test fun convertsOnlyVerifiedPositiveDurations() {
        assertEquals(LatencyResult.Success(100), ProbeLatency.result(330))
        assertEquals(LatencyResult.Success(1), ProbeLatency.result(1))
        assertEquals(LatencyResult.Success(1000), ProbeLatency.result(3300))
        assertEquals(LatencyResult.Failed, ProbeLatency.result(0))
        assertEquals(LatencyResult.Failed, ProbeLatency.result(-1))
        assertEquals(LatencyResult.Failed, ProbeLatency.result(Int.MIN_VALUE))
    }
}
