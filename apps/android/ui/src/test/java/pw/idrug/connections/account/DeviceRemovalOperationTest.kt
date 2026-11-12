package pw.idrug.connections.account

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class DeviceRemovalOperationTest {
    @Test fun cancellationAfterRequestReleasesBusyDeviceWithoutInventingSuccess() = runBlocking {
        val dispatched = CompletableDeferred<Unit>()
        val deleting = mutableSetOf("device")
        var success = false
        var failure = false
        val job = launch {
            executeDeviceRemoval(
                remove = { dispatched.complete(Unit); awaitCancellation() },
                onRemoved = { success = true },
                onFailure = { failure = true },
                onFinished = { deleting.remove("device") },
            )
        }
        dispatched.await()
        job.cancelAndJoin()
        assertTrue(deleting.isEmpty())
        assertFalse(success)
        assertFalse(failure) // Cancellation must not be turned into a retryable API failure.
    }

    @Test fun acceptedRemovalIsReconciledBeforeBusyStateIsReleased() = runBlocking {
        val events = mutableListOf<String>()
        executeDeviceRemoval(
            remove = { AccountDeviceRemoval(AccountDeviceRemovalStatus.COMPLETED, "device", emptyList()) },
            onRemoved = { events += "reconcile:${it.deviceId}" },
            onFailure = { fail("Unexpected failure") },
            onFinished = { events += "idle" },
        )
        assertEquals(listOf("reconcile:device", "idle"), events)
    }
}
