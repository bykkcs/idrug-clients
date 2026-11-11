package pw.idrug.connections.account

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class DeviceRemovalRecoveryTest {
    @Test fun `current device retries admission until panel unlink completes`() = runBlocking {
        var refreshes = 0
        val waits = mutableListOf<Long>()
        assertTrue(recoverSubscriptionAfterRemoval(
            stillActive = { true },
            slotReleased = { true },
            refreshSubscription = {
                if (++refreshes < 3) throw IllegalStateException("device_revoked")
            },
            pause = { waits += it },
            retryRefreshOn = { it.message == "device_revoked" }
        ))
        assertEquals(3, refreshes)
        assertEquals(listOf(5_000L, 5_000L), waits)
    }

    @Test fun `unrelated subscription failure is not retried`() = runBlocking {
        var refreshes = 0
        try {
            recoverSubscriptionAfterRemoval(
                stillActive = { true }, slotReleased = { true },
                refreshSubscription = { refreshes++; error("network") },
                pause = { fail("Unexpected retry") },
                retryRefreshOn = { it.message == "device_revoked" }
            )
            fail("Failure must propagate")
        } catch (failure: IllegalStateException) {
            assertEquals("network", failure.message)
        }
        assertEquals(1, refreshes)
    }

    @Test fun `released slot immediately downloads subscription`() = runBlocking {
        val events = mutableListOf<String>()
        assertTrue(recoverSubscriptionAfterRemoval({ true },
            { events += "devices"; true }, { events += "subscription" }, { fail("Must not wait") }))
        assertEquals(listOf("devices", "subscription"), events)
    }

    @Test fun `pending server removal waits then refreshes once`() = runBlocking {
        var polls = 0
        var refreshes = 0
        var waits = 0
        assertTrue(recoverSubscriptionAfterRemoval({ true }, { ++polls == 3 },
            { refreshes++ }, { waits++ }))
        assertEquals(3, polls)
        assertEquals(2, waits)
        assertEquals(1, refreshes)
    }

    @Test fun `unresolved removal has bounded work and does not download`() = runBlocking {
        var polls = 0
        assertFalse(recoverSubscriptionAfterRemoval({ true }, { polls++; false },
            { fail("Slot is still occupied") }, {}))
        assertEquals(6, polls)
    }

    @Test fun `logout while waiting prevents further requests`() = runBlocking {
        var active = true
        var polls = 0
        assertFalse(recoverSubscriptionAfterRemoval({ active }, { polls++; false },
            { fail("Session changed") }, { active = false }))
        assertEquals(1, polls)
    }

    @Test fun `cancellation does not turn into recovery success`() = runBlocking {
        try {
            recoverSubscriptionAfterRemoval({ true }, { throw CancellationException() },
                { fail("Cancelled") }, {})
            fail("Cancellation must propagate")
        } catch (_: CancellationException) { }
    }
}
