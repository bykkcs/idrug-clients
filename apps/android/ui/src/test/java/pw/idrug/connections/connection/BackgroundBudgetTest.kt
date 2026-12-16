package pw.idrug.connections.connection

import org.junit.Assert.assertEquals
import org.junit.Test
import pw.idrug.connections.vpn.logging.RuntimeSamplingPolicy
import pw.idrug.connections.engine.xray.HevResourcePolicy

class BackgroundBudgetTest {
    @Test fun `healthy idle failover backs off with a finite detection budget`() {
        assertEquals(180_000L, failoverProbeInterval(false, 0))
        assertEquals(360_000L, failoverProbeInterval(false, 2))
        assertEquals(540_000L, failoverProbeInterval(false, 99))
        assertEquals(30_000L, failoverProbeInterval(true, 0))
        assertEquals(60_000L, failoverProbeInterval(true, 1))
        assertEquals(240_000L, failoverProbeInterval(true, 99))
    }
    @Test fun `profiler is slower in background and without VPN`() {
        assertEquals(2_000L, RuntimeSamplingPolicy.intervalMillis(true, true))
        assertEquals(10_000L, RuntimeSamplingPolicy.intervalMillis(false, true))
        assertEquals(30_000L, RuntimeSamplingPolicy.intervalMillis(false, false))
    }
    @Test fun `native stacks have a bounded admission budget`() {
        assertEquals(256, HevResourcePolicy.maxSessions(true))
        assertEquals(1024, HevResourcePolicy.maxSessions(false))
        assertEquals(84 * 1024, HevResourcePolicy.TASK_STACK_BYTES)
    }
}
