package pw.idrug.connections.connection

import org.junit.Assert.*
import org.junit.Test

class ConnectionHealthTest {
    @Test fun `core success never implies VPN path proof`() {
        val proof = ConnectionHealthProbe(true, null, bypassed = true)
        assertEquals(HealthEvidence.CORE_PROXY, proof.evidence)
        assertEquals(true, proof.healthy)
        assertEquals(HealthEvidence.BYPASSED, ConnectionHealthProbe(null, null, true).evidence)
        assertNull(ConnectionHealthProbe(null, null).healthy)
    }
    @Test fun `path failure overrides core success`() {
        val proof = ConnectionHealthProbe(true, false)
        assertEquals(false, proof.healthy)
        assertEquals(HealthEvidence.VPN_PATH, proof.evidence)
    }
    @Test fun `history records transitions only and remains bounded`() {
        var state = ConnectionHealthSnapshot()
        repeat(12) { index ->
            state = reduceConnectionHealth(state, if (index % 2 == 0) HealthState.HEALTHY else HealthState.DEGRADED,
                HealthEvidence.CORE_PROXY, HealthIssue.PATH_UNVERIFIED, index.toLong())
        }
        assertEquals(5, state.history.size)
        val same = reduceConnectionHealth(state, state.status, state.evidence, state.issue, 50)
        assertEquals(state.history, same.history)
        val stopped = reduceConnectionHealth(same, HealthState.UNKNOWN, HealthEvidence.UNAVAILABLE, HealthIssue.NONE, 60)
        assertEquals(same.lastHealthyAtMillis, stopped.lastHealthyAtMillis)
        assertEquals(same.checkedAtMillis, stopped.checkedAtMillis)
        assertEquals(HealthState.UNKNOWN, stopped.status)
    }
    @Test fun `only first failed sample gets short confirmation`() {
        assertEquals(3_000L, healthProbeDelay(false, 1, 3_000, 20_000))
        assertEquals(60_000L, healthProbeDelay(false, 2, 3_000, 20_000))
        assertEquals(180_000L, healthProbeDelay(false, 2, 3_000, 180_000))
        assertEquals(20_000L, healthProbeDelay(true, 0, 3_000, 20_000))
    }
    @Test fun `new owner or physical path invalidates current proof but retains history`() {
        val healthy = reduceConnectionHealth(ConnectionHealthSnapshot(), HealthState.HEALTHY,
            HealthEvidence.VPN_PATH, HealthIssue.NONE, 100)
        val reset = invalidateConnectionHealth(healthy, 200)
        assertEquals(HealthState.UNKNOWN, reset.status)
        assertEquals(HealthEvidence.UNAVAILABLE, reset.evidence)
        assertEquals(100L, reset.lastHealthyAtMillis)
        assertEquals(100L, reset.checkedAtMillis)
        assertEquals(healthy.history.first(), reset.history.first())
        assertEquals(reset, invalidateConnectionHealth(reset, 300))
    }
}
