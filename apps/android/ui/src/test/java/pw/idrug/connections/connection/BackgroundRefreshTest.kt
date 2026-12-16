package pw.idrug.connections.connection

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.sync.Mutex
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class BackgroundRefreshTest {
    private val due = SubscriptionMetadata("https://example.test/sub", "test", updatedAt = 1L)

    @Test fun queuedAutomaticRequestsObserveTheFirstSuccessfulCheck() = runBlocking {
        var stored = due
        val lock = Mutex()
        val entry = ExternalSubscriptionRefresh(lock, { stored }) { 1 }
        val worker = ExternalSubscriptionRefresh(lock, { stored }) { 1 }
        val publish = CompletableDeferred<Unit>()
        var requests = 0
        val callers = List(16) { if (it % 2 == 0) entry else worker }
        val jobs = callers.map { caller ->
            assertEquals(listOf("sub"), caller.due(listOf("sub"), System.currentTimeMillis()))
            async(start = CoroutineStart.UNDISPATCHED) {
                caller.refresh("sub", automatic = true) {
                    requests++
                    publish.await()
                    // This is the timestamp written on either a new document or HTTP 304.
                    stored = it.copy(updatedAt = System.currentTimeMillis())
                }
            }
        }
        publish.complete(Unit)
        assertEquals(1, jobs.awaitAll().count { it })
        assertEquals(1, requests)
    }

    @Test fun disabledOrRescheduledAutomaticUpdatesNeverSuppressManualRefresh() = runBlocking {
        var hours: Int? = 1
        val now = System.currentTimeMillis()
        val stored = due.copy(updatedAt = now - 2 * 3_600_000L)
        val gate = ExternalSubscriptionRefresh(Mutex(), { stored }) { hours }
        assertEquals(listOf("sub"), gate.due(listOf("sub"), now))
        hours = 6
        assertFalse(gate.refresh("sub", automatic = true) { error("Interval changed") })
        hours = null
        assertFalse(gate.refresh("sub", automatic = true) { error("Disabled") })
        assertTrue(gate.refresh("sub", automatic = false) { assertEquals(stored, it) })
    }

    @Test fun providerIntervalAndSourceAreCheckedAgainBeforeIO() = runBlocking {
        var stored: SubscriptionMetadata? = due
        val gate = ExternalSubscriptionRefresh(Mutex(), { stored }) { 1 }
        val now = System.currentTimeMillis()
        assertEquals(listOf("sub"), gate.due(listOf("sub"), now))
        stored = due.copy(updatedAt = now - 2 * 3_600_000L, updateIntervalHours = 24)
        assertFalse(gate.refresh("sub", automatic = true) { error("Provider interval") })
        for (source in listOf(ProfileSource.IDRUG_ACCOUNT, ProfileSource.MANUAL)) {
            stored = due.copy(source = source)
            assertTrue(gate.due(listOf("sub"), now).isEmpty())
            assertFalse(gate.refresh("sub", automatic = true) { error("Wrong source") })
        }
        stored = null
        assertFalse(gate.refresh("sub", automatic = true) { error("Deleted") })
    }

    @Test fun failureLeavesTheSubscriptionEligibleForWorkerRetry() = runBlocking {
        val gate = ExternalSubscriptionRefresh(Mutex(), { due }) { 1 }
        val failure = runCatching { gate.refresh("sub", automatic = true) { error("Offline") } }
        assertEquals("Offline", failure.exceptionOrNull()?.message)
        assertTrue(gate.refresh("sub", automatic = true) { assertEquals(due, it) })
    }

    @Test fun routingBurstReusesOnlyRecentSuccessfulChecksWithACurrentFile() {
        val interval = SMART_BACKGROUND_MIN_INTERVAL_MS
        val now = 3_600_000L
        assertTrue(canReuseSmartRouting(true, now, now, interval))
        assertTrue(canReuseSmartRouting(true, now - interval + 1, now, interval))
        assertFalse(canReuseSmartRouting(true, now - interval, now, interval))
        assertFalse(canReuseSmartRouting(true, now, now, 0L))
        assertFalse(canReuseSmartRouting(false, now, now, interval))
        assertFalse(canReuseSmartRouting(true, now + 1, now, interval))
        assertFalse(canReuseSmartRouting(true, 0L, now, 6 * 3_600_000L))
    }
}
