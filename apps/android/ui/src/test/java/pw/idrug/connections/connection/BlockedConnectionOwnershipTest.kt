package pw.idrug.connections.connection

import org.junit.Assert.*
import org.junit.Test

class BlockedConnectionOwnershipTest {
    @Test fun rejectedPendingBDoesNotStopStillRunningA() {
        assertFalse(shouldStopBlockedConnection(true, true, false, true, false, false))
    }

    @Test fun blockedEstablishedSubscriptionStopsAfterProfileIdsAreMigrated() {
        assertTrue(shouldStopBlockedConnection(true, true, false, false, false, false))
    }

    @Test fun acceptedPendingBMustStopEvenBeforeItsNativeConfigurationIsPublished() {
        assertTrue(shouldStopBlockedConnection(true, true, false, true, false, true))
    }

    @Test fun revocationOfPreviousOwnerCannotBeHiddenByANewerPendingName() {
        assertTrue(shouldStopBlockedConnection(true, false, true, true, false, false))
    }

    @Test fun allowedOrUnrelatedSubscriptionCannotStopTheActiveTunnel() {
        assertFalse(shouldStopBlockedConnection(false, true, true, true, true, true))
        assertFalse(shouldStopBlockedConnection(true, false, false, false, false, false))
    }
}
