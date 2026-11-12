package pw.idrug.connections.connection

import org.junit.Assert.*
import org.junit.Test

class AutoFailoverPolicyTest {
    @Test fun aConfigOwnedBindingGenerationDoesNotForgetTriedReserves() {
        val policy = AutoFailoverPolicy()
        policy.observeNetwork(1L to 1L)
        assertEquals("b", policy.next("a", listOf("a", "b"), 0))
        policy.observeNetwork(1L to 2L)
        assertFalse(policy.sample(false, 1))
        assertTrue(policy.sample(false, 3_001))
        assertNull(policy.next("b", listOf("a", "b"), 3_001))
    }
    @Test fun physicalRecoveryDoesNotInheritADeadPathsReserveCooldown() {
        val policy = AutoFailoverPolicy()
        policy.observeNetwork(1L to 1L)
        assertEquals("b", policy.next("a", listOf("b"), 0))
        policy.exhausted(1)
        policy.observeNetwork(null)
        policy.observeNetwork(1L to 2L)
        assertFalse(policy.sample(false, 2))
        assertTrue(policy.sample(false, 3_002))
        assertEquals("b", policy.next("a", listOf("b"), 3_002))
    }
    @Test fun nativeGroupGetsOneRecoveryWindowBeforeEscalatingToExternalReserves() {
        val policy = AutoFailoverPolicy()
        assertFalse(policy.sample(false, 0, minimumFailureMillis = 45_000))
        assertFalse(policy.sample(false, 3_000, minimumFailureMillis = 45_000))
        assertTrue(policy.sample(false, 45_000, minimumFailureMillis = 45_000))
    }

    @Test fun nativeRecoveryAndPhysicalInterruptionRestartTheEscalationWindow() {
        val policy = AutoFailoverPolicy()
        policy.sample(false, 0, minimumFailureMillis = 45_000)
        assertFalse(policy.sample(true, 20_000, minimumFailureMillis = 45_000))
        assertFalse(policy.sample(false, 25_000, minimumFailureMillis = 45_000))
        policy.inconclusive()
        assertFalse(policy.sample(false, 60_000, minimumFailureMillis = 45_000))
        assertFalse(policy.sample(false, 70_000, minimumFailureMillis = 45_000))
        assertTrue(policy.sample(false, 105_000, minimumFailureMillis = 45_000))
    }
    @Test fun recoveryRequiresEnabledSettingAndAtLeastOneReserve() {
        assertFalse(AutoFailoverSettings.canRecover(false, listOf("reserve")))
        assertFalse(AutoFailoverSettings.canRecover(true, emptyList()))
        assertTrue(AutoFailoverSettings.canRecover(true, listOf("reserve")))
        assertFalse(AutoFailoverSettings.canRecover(true, AutoFailoverSettings.decode("broken")))
    }

    @Test fun cancellingRecoveryStopsOnlyProvisionalOrHeldConnections() {
        assertFalse(AutoFailoverSettings.mustStopCancelledRecovery(false, false, false))
        assertTrue(AutoFailoverSettings.mustStopCancelledRecovery(false, true, false))
        assertTrue(AutoFailoverSettings.mustStopCancelledRecovery(false, false, true))
        assertFalse(AutoFailoverSettings.mustStopCancelledRecovery(true, true, false))
        assertFalse(AutoFailoverSettings.mustStopCancelledRecovery(true, false, true))
    }

    @Test fun requiresConsecutiveFailures() {
        val policy = AutoFailoverPolicy()
        assertFalse(policy.sample(false, 0))
        assertFalse(policy.sample(true, 1))
        assertFalse(policy.sample(false, 2))
        assertTrue(policy.sample(false, 3))
    }

    @Test fun lostPhysicalNetworkBreaksFailureStreak() {
        val policy = AutoFailoverPolicy()
        assertFalse(policy.observeNetwork(1L to 1L))
        assertFalse(policy.sample(false, 0))
        assertTrue(policy.observeNetwork(null))
        assertFalse(policy.observeNetwork(1L to 2L))
        assertFalse(policy.sample(false, 20_000))
        assertTrue(policy.sample(false, 23_000))
    }

    @Test fun physicalNetworkChangeBreaksFailureStreak() {
        val policy = AutoFailoverPolicy()
        assertFalse(policy.observeNetwork(1L to 1L))
        assertFalse(policy.sample(false, 0))
        assertTrue(policy.observeNetwork(2L to 2L))
        assertFalse(policy.sample(false, 20_000))
        assertTrue(policy.sample(false, 23_000))
    }

    @Test fun inconclusiveProbeKeepsReserveHistoryAndCooldown() {
        val policy = AutoFailoverPolicy()
        assertEquals("b", policy.next("a", listOf("a", "b", "c"), 0))
        assertFalse(policy.sample(false, 1))
        policy.inconclusive()
        assertFalse(policy.sample(false, 2))
        assertEquals("c", policy.next("b", listOf("a", "b", "c"), 3))
        policy.deferUnverified(4)
        assertNull(policy.next("c", listOf("a", "b", "c"), 5))
        assertEquals(AutoFailoverPolicy.RETRY_MILLIS, policy.waitMillis(4, 3_000))
    }

    @Test fun unverifiedReserveRoundNeedsFreshFailuresAfterBackoff() {
        val policy = AutoFailoverPolicy()
        assertFalse(policy.sample(false, 0))
        assertTrue(policy.sample(false, 3_000))
        policy.deferUnverified(3_000)
        assertFalse(policy.sample(false, 123_000))
        assertTrue(policy.sample(false, 126_000))
    }

    @Test fun switchingIdsDoesNotResetTheIncident() {
        val policy = AutoFailoverPolicy()
        assertEquals("b", policy.next("a", listOf("a", "b", "c"), 0))
        assertEquals("c", policy.next("b", listOf("a", "b", "c"), 1))
        assertNull(policy.next("c", listOf("a", "b", "c"), 2))
    }

    @Test fun briefRecoveryCannotCausePingPong() {
        val policy = AutoFailoverPolicy()
        assertEquals("b", policy.next("a", listOf("a", "b"), 0))
        policy.sample(true, 1)
        policy.sample(false, 10)
        assertNull(policy.next("b", listOf("a", "b"), 11))
    }

    @Test fun stableRecoveryAllowsANewIncident() {
        val policy = AutoFailoverPolicy()
        policy.next("a", listOf("b"), 0)
        policy.sample(true, 10)
        policy.sample(true, 120_010)
        assertEquals("a", policy.next("b", listOf("a"), 120_011))
    }

    @Test fun exhaustedReservesWaitBeforeAnotherBoundedRound() {
        val policy = AutoFailoverPolicy()
        policy.next("a", listOf("b"), 0)
        policy.exhausted(10)
        assertNull(policy.next("b", listOf("a"), 11))
        assertEquals(120_000L, policy.waitMillis(10, 3_000))
        policy.beginRetry(120_009)
        assertNull(policy.next("b", listOf("a"), 120_009))
        policy.beginRetry(120_010)
        assertEquals("a", policy.next("b", listOf("a"), 120_010))
    }

    @Test fun resetForManualActionOrSettingsStartsFresh() {
        val policy = AutoFailoverPolicy()
        policy.next("a", listOf("b"), 0)
        policy.exhausted(1)
        policy.reset()
        assertFalse(policy.sample(false, 2))
        assertEquals("b", policy.next("a", listOf("b"), 3))
    }

    @Test fun candidatesAreExplicitOrderedAndDeduplicatedByAttempts() {
        val policy = AutoFailoverPolicy()
        assertEquals("c", policy.next("a", listOf("c", "c", "b"), 0))
        assertEquals("b", policy.next("c", listOf("c", "c", "b"), 1))
        assertNull(policy.next("b", emptyList(), 2))
    }

    @Test fun corruptSettingsDoNotEnableArbitraryFallbacks() {
        assertEquals(emptyList<String>(), AutoFailoverSettings.decode("broken"))
        assertEquals(emptyList<String>(), AutoFailoverSettings.decode("[\"not-an-id\"]"))
        val id = "00000000-0000-0000-0000-000000000001"
        assertEquals(listOf(id), AutoFailoverSettings.decode(AutoFailoverSettings.encode(listOf(id, id))))
    }
}
