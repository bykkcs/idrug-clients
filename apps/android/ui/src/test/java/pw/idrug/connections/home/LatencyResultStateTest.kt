package pw.idrug.connections.home

import org.junit.Assert.assertEquals
import org.junit.Test
import pw.idrug.connections.engine.data.network.LatencyResult

class LatencyResultStateTest {
    @Test
    fun `active test is displayed without erasing its saved result`() {
        val results = mapOf(
            "working" to LatencyResult.Success(42),
            "failed" to LatencyResult.Failed
        )

        assertEquals(
            mapOf(
                "working" to LatencyResult.Testing,
                "failed" to LatencyResult.Failed
            ),
            displayedLatencyResults(results, setOf("working"))
        )
        assertEquals(LatencyResult.Success(42), results["working"])
    }

    @Test
    fun `latency results survive persistence without transient testing state`() {
        val results = mapOf(
            "success" to LatencyResult.Success(73),
            "failed" to LatencyResult.Failed,
            "insecure" to LatencyResult.Insecure,
            "testing" to LatencyResult.Testing
        )

        assertEquals(
            results - "testing",
            decodePersistedLatencyResults(encodePersistedLatencyResults(results))
        )
    }

    @Test
    fun `fab follows user scroll direction but ignores layout movement`() {
        val firstScroll = resolveFabVisibilityAfterScroll(
                currentVisible = true,
                accumulatedDownPx = 0,
                previousIndex = 0,
                previousOffset = 10,
                index = 0,
                offset = 30,
                scrollInProgress = true,
                hideThresholdPx = 48
            )
        assertEquals(true, firstScroll.visible)
        assertEquals(20, firstScroll.accumulatedDownPx)
        assertEquals(
            false,
            resolveFabVisibilityAfterScroll(
                currentVisible = firstScroll.visible,
                accumulatedDownPx = firstScroll.accumulatedDownPx,
                previousIndex = 0,
                previousOffset = 30,
                index = 0,
                offset = 60,
                scrollInProgress = true,
                hideThresholdPx = 48
            ).visible
        )
        assertEquals(
            true,
            resolveFabVisibilityAfterScroll(
                currentVisible = false,
                accumulatedDownPx = 0,
                previousIndex = 2,
                previousOffset = 20,
                index = 2,
                offset = 8,
                scrollInProgress = true,
                hideThresholdPx = 48
            ).visible
        )
        assertEquals(
            true,
            resolveFabVisibilityAfterScroll(
                currentVisible = true,
                accumulatedDownPx = 0,
                previousIndex = 1,
                previousOffset = 0,
                index = 2,
                offset = 0,
                scrollInProgress = false,
                hideThresholdPx = 48
            ).visible
        )
    }
}
