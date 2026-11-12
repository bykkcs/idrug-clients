package pw.idrug.connections.account

import org.junit.Assert.*
import org.junit.Test

class AccountSyncCheckpointTest {
    @Test fun transientFailureRetriesButSuccessfulDownloadDoesNot() {
        val checkpoint = AccountSyncCheckpoint()
        assertTrue(checkpoint.shouldSync("sub", 0))
        checkpoint.failed("sub", 0, retryable = true)
        assertFalse(checkpoint.shouldSync("sub", 29_999))
        assertTrue(checkpoint.shouldSync("sub", 30_000))
        checkpoint.succeeded("sub")
        assertFalse(checkpoint.shouldSync("sub", 60_000))
        assertTrue(checkpoint.shouldSync("changed-sub", 60_000))
    }

    @Test fun permanentDenialNeedsExplicitAccountEventToRetry() {
        val checkpoint = AccountSyncCheckpoint()
        checkpoint.failed("sub", 0, retryable = false)
        assertFalse(checkpoint.shouldSync("sub", 1_000_000))
        checkpoint.reset()
        assertTrue(checkpoint.shouldSync("sub", 1_000_000))
    }
}
