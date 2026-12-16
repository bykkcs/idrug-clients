package pw.idrug.connections.connection

import kotlinx.coroutines.*
import org.junit.Assert.*
import org.junit.Test
import pw.idrug.connections.engine.data.network.trafficHealthProbe

class HealthProbeScheduleTest {
    @Test fun changingPathsDiscardsOldDeadlineCounterAndFailuresEvenForSameCommand() {
        val s = HealthProbeSchedule()
        assertTrue(s.observe(0, 3, true))
        repeat(3) { s.record(1000, true, 4096) }
        assertEquals(240_000L, s.delayMillis(1000, false))
        assertFalse(s.observe(2000, 3, false))
        assertEquals(239_000L, s.delayMillis(2000, false))
        assertTrue(s.observe(2000, 4, false))
        assertFalse(s.canSkip(2000, false, true) { error("Old counter was reused") })
        assertEquals(12_000L, s.delayMillis(2000, false))
        assertEquals(0L, s.delayMillis(2000, true))
        s.record(14000, false)
        assertEquals(3000L, s.delayMillis(14000, false))
        s.record(17000, false)
        assertEquals(60_000L, s.delayMillis(17000, false))
        assertTrue(s.observe(20000, null, false))
        assertFalse(s.observe(21000, null, false))
        assertTrue(s.observe(30000, 4, false))
        s.record(42000, false)
        assertEquals(3000L, s.delayMillis(42000, false))
    }

    @Test fun stableTrafficSkipsScansButManualAndWeakEvidenceStillRequireChecks() {
        val s = HealthProbeSchedule()
        assertTrue(s.observe(0, 1, true))
        assertFalse(s.canSkip(0, false, true) { error("No previous evidence") })
        s.record(10, true, 1_000)
        assertFalse(s.canSkip(20, true, true) { error("Explicit check") })
        assertFalse(s.canSkip(20, false, false) { error("Degraded path") })
        assertFalse(s.canSkip(20, false, true) { 5_095 })
        assertFalse(s.canSkip(20, false, true) { 0 })
        assertTrue(s.canSkip(20, false, true) { 5_096 })
        assertEquals(120_000L, s.delayMillis(20, false))
        assertFalse(s.canSkip(20, false, true) { 5_096 })
        assertTrue(s.observe(30, 1, true))
        assertFalse(s.canSkip(30, false, true) { error("New owner") })
    }

    @Test fun anHourOfSustainedTrafficRequiresOnlyTheInitialActiveProbe() {
        val s = HealthProbeSchedule()
        s.observe(0, 1, true)
        var now = 0L
        var checks = 0
        var reads = 0
        while (true) {
            now += s.delayMillis(now, false)
            if (now > 3_600_000L) break
            if (!s.canSkip(now, false, checks > 0) { reads++; now * 1024 }) {
                checks++
                s.record(now, true, now * 1024)
            }
        }
        assertEquals(1, checks)
        assertEquals(16, reads)
    }

    @Test fun sleepingCancelsBothTheActiveCallAndItsHedgeAndResumesWithoutFakeFailure() = runBlocking {
        var awake = false
        val probe = AwakeHealthProbe { awake }
        assertNull(probe.run { error("No call while sleeping") })
        awake = true
        var sent = 0
        var cancelled = 0
        val started = CompletableDeferred<Unit>()
        val pending = async {
            probe.run {
                val ok = trafficHealthProbe(60_000) {
                    sent++
                    started.complete(Unit)
                    try { awaitCancellation() } finally { cancelled++ }
                }
                ConnectionHealthProbe(ok, null)
            }
        }
        withTimeout(2000) { started.await() }
        probe.pause()
        assertNull(withTimeout(2000) { pending.await() })
        assertEquals(1, sent)
        assertEquals(1, cancelled)
        assertEquals(true, probe.run { ConnectionHealthProbe(true, null) }?.healthy)
    }

    @Test fun interruptedPowerSampleDoesNotStrandALazyProbe() = runBlocking {
        var fail = true
        val probe = AwakeHealthProbe {
            if (fail) error("power service unavailable")
            true
        }
        val ex = runCatching {
            withTimeout(2000) { probe.run { error("must not start") } }
        }.exceptionOrNull()
        assertEquals("power service unavailable", ex?.message)
        fail = false
        assertEquals(true, probe.run { ConnectionHealthProbe(true, null) }?.healthy)
    }

    @Test fun unrelatedErrorsAndCancellationsAreNotTreatedAsSleep() = runBlocking {
        val probe = AwakeHealthProbe { true }
        val error = runCatching { probe.run { error("test") } }.exceptionOrNull()
        assertEquals("test", error?.message)
        val stopped = runCatching { probe.run { throw CancellationException("stop") } }.exceptionOrNull()
        assertEquals("stop", stopped?.message)
    }
}
