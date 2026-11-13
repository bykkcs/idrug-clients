package pw.idrug.connections.vpn

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NetworkInterruptionTrackerTest {
    @Test fun `validation recovery is an edge and initial validation is not a restart`() {
        val tracker = NetworkInterruptionTracker<Int>()
        tracker.observeValidation(1, 1, null, false)
        tracker.observeValidation(1, 1, false, true)
        assertFalse(tracker.needsRecovery(1, true))
        tracker.observeValidation(1, 1, true, false)
        assertFalse(tracker.needsRecovery(1, true))
        tracker.observeValidation(1, 1, false, true)
        assertTrue(tracker.needsRecovery(1, true))
        tracker.acknowledge(1, tracker.revision(1))
        tracker.observeValidation(1, 1, true, true)
        assertFalse(tracker.needsRecovery(1, true))
    }

    @Test fun `validation of unused and retired paths cannot disturb active connection`() {
        val tracker = NetworkInterruptionTracker<Int>()
        tracker.observeValidation(1, 2, true, false)
        tracker.observeValidation(1, 2, false, true)
        assertFalse(tracker.needsRecovery(1, true))
        tracker.observeValidation(2, 2, true, false)
        tracker.forget(2)
        tracker.observeValidation(2, 2, false, true)
        assertFalse(tracker.needsRecovery(2, true))
    }
    @Test fun `acknowledgment cannot consume an interruption delivered during recovery`() {
        val tracker = NetworkInterruptionTracker<Int>()
        tracker.mark(122)
        val old = tracker.revision(122)
        tracker.mark(122)
        tracker.acknowledge(122, old)
        assertTrue(tracker.needsRecovery(122, true))
        tracker.acknowledge(122, tracker.revision(122))
        assertFalse(tracker.needsRecovery(122, true))
    }
    @Test fun `same LTE network recovers after suspension`() {
        val tracker = NetworkInterruptionTracker<Int>()
        tracker.observe(122, 122, true)
        tracker.observe(122, 122, false)
        assertFalse(tracker.needsRecovery(122, false))
        tracker.observe(122, 122, true)
        assertTrue(tracker.needsRecovery(122, true))
    }

    @Test fun `short interruption survives coalesced callback processing`() {
        val tracker = NetworkInterruptionTracker<Int>()
        tracker.observe(122, 122, false)
        repeat(10) { tracker.observe(122, 122, true) }
        assertTrue(tracker.needsRecovery(122, true))
    }

    @Test fun `healthy repeated callbacks do not rebuild tunnel`() {
        val tracker = NetworkInterruptionTracker<Int>()
        repeat(100) { tracker.observe(122, 122, true) }
        assertFalse(tracker.needsRecovery(122, true))
    }

    @Test fun `unused suspended network does not affect selected path`() {
        val tracker = NetworkInterruptionTracker<Int>()
        tracker.observe(121, 122, false)
        assertFalse(tracker.needsRecovery(121, true))
        assertFalse(tracker.needsRecovery(122, true))
    }

    @Test fun `no selected path cannot create interruption`() {
        val tracker = NetworkInterruptionTracker<Int>()
        tracker.observe(122, null, false)
        assertFalse(tracker.needsRecovery(122, true))
    }

    @Test fun `read does not consume recovery before rebuild`() {
        val tracker = NetworkInterruptionTracker<Int>()
        tracker.observe(122, 122, false)
        repeat(3) { assertTrue(tracker.needsRecovery(122, true)) }
    }

    @Test fun `retired monitoring generation cannot trigger another rebuild`() {
        val tracker = NetworkInterruptionTracker<Int>()
        tracker.observe(122, 122, false)
        tracker.clear()
        tracker.observe(122, 122, true)
        assertFalse(tracker.needsRecovery(122, true))
    }

    @Test fun `different replacement network is not marked interrupted`() {
        val tracker = NetworkInterruptionTracker<Int>()
        tracker.observe(122, 122, false)
        assertFalse(tracker.needsRecovery(123, true))
        assertTrue(tracker.needsRecovery(122, true))
    }
}
