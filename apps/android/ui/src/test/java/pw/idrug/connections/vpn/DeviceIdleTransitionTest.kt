package pw.idrug.connections.vpn

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DeviceIdleTransitionTest {
    @Test fun `idle entry does no network work and exit retires exactly once`() {
        val state = DeviceIdleTransition(false)
        assertFalse(state.update(false))
        assertFalse(state.update(true))
        assertFalse(state.update(true))
        assertTrue(state.update(false))
        assertFalse(state.update(false))
        assertFalse(state.update(true))
        assertTrue(state.update(false))
    }

    @Test fun `service created during idle recovers on maintenance window`() {
        val state = DeviceIdleTransition(true)
        assertTrue(state.update(false))
        assertFalse(state.update(false))
    }

    @Test fun `light idle alone recovers when networking restrictions end`() {
        val state = DeviceIdleTransition(false)
        assertFalse(state.update(false, true))
        assertTrue(state.update(false, false))
        assertFalse(state.update(false, false))
        assertTrue(DeviceIdleTransition(false, true).update(false, false))
    }

    @Test fun `transition from light to deep idle does not retire transports early`() {
        val state = DeviceIdleTransition(false, true)
        assertFalse(state.update(true, true))
        assertFalse(state.update(true, false))
        assertTrue(state.update(false, false))
        assertFalse(state.update(false, false))
    }

    @Test fun enteringEitherIdleModeImmediatelyPausesProbesOncePerSleep() {
        var paused = 0
        val state = DeviceIdleTransition(false) { paused++ }
        assertFalse(state.update(false, true))
        assertFalse(state.update(true, true))
        assertFalse(state.update(true, false))
        org.junit.Assert.assertEquals(1, paused)
        assertTrue(state.update(false))
        assertFalse(state.update(true))
        assertFalse(state.update(true))
        org.junit.Assert.assertEquals(2, paused)
    }
}
