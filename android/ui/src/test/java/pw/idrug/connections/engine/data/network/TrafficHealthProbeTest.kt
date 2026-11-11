package pw.idrug.connections.engine.data.network

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Test

class TrafficHealthProbeTest {
    @Test fun fastSuccessDoesNotSendTheSecondRequest() = runBlocking {
        var calls = 0
        assertTrue(trafficHealthProbe(60_000) { calls++; true })
        assertEquals(1, calls)
    }

    @Test fun bothProvidersMustFailToReportFailure() = runBlocking {
        val urls = mutableListOf<String>()
        assertFalse(trafficHealthProbe(0) { urls += it; false })
        assertEquals(2, urls.distinct().size)
    }

    @Test fun secondProviderCanRescueFailure() = runBlocking {
        assertTrue(trafficHealthProbe(0) { it.contains("cloudflare") })
    }

    @Test fun successfulHedgeCancelsHungPrimary() = runBlocking {
        val started = CompletableDeferred<Unit>()
        var cancelled = false
        val result = withTimeout(5_000) {
            trafficHealthProbe(0) {
                if (it.contains("gstatic")) {
                    started.complete(Unit)
                    try { awaitCancellation() } finally { cancelled = true }
                } else {
                    started.await()
                    true
                }
            }
        }
        assertTrue(result)
        assertTrue(cancelled)
    }
}
