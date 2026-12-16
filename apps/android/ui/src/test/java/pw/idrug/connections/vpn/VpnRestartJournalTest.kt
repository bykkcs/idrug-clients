package pw.idrug.connections.vpn

import org.junit.Assert.*
import org.junit.Test

class VpnRestartJournalTest {
    private var disk: VpnRestartRecord? = null
    private fun process() = VpnRestartJournal({ disk }, { disk = it })

    @Test fun `process death restores desired config but explicit stop survives new process`() {
        process().remember("profile-a", 7, 10, false)
        assertEquals("profile-a", process().claimRestart(7, 100)?.configurationId)
        process().clear()
        assertNull(process().claimRestart(7, 200))
    }

    @Test fun `reboot and unavailable boot identity never resurrect old intent`() {
        process().remember("profile-a", 7, 10, false)
        assertNull(process().claimRestart(8, 100))
        process().remember("profile-a", -1, 10, false)
        assertNull(process().claimRestart(-1, 100))
    }

    @Test fun `native crash loop is bounded even if each startup reaches connected`() {
        process().remember("profile-a", 7, 10, false)
        repeat(3) { attempt ->
            assertNotNull(process().claimRestart(7, 100L + attempt))
            process().remember("profile-a", 7, 101L + attempt, true)
        }
        assertNull(process().claimRestart(7, 110))
        assertNull(disk)
    }

    @Test fun `stable running interval replenishes budget and automatic switch preserves it`() {
        process().remember("profile-a", 7, 10, false)
        repeat(3) { assertNotNull(process().claimRestart(7, 100L + it)) }
        process().remember("profile-b", 7, 104, true)
        assertEquals(3, disk?.restartCount)
        assertEquals("profile-b", process().claimRestart(7, 600_101)?.configurationId)
        assertEquals(1, disk?.restartCount)
    }

    @Test fun `new explicit user connect gets new budget`() {
        process().remember("profile-a", 7, 10, false)
        repeat(3) { assertNotNull(process().claimRestart(7, 100L + it)) }
        process().remember("profile-b", 7, 200, false)
        assertNotNull(process().claimRestart(7, 201))
        assertEquals(1, disk?.restartCount)
    }

    @Test fun `failed durable claim does not authorize startup`() {
        process().remember("profile-a", 7, 10, false)
        val broken = VpnRestartJournal({ disk }, { error("disk unavailable") })
        assertTrue(runCatching { broken.claimRestart(7, 100) }.isFailure)
    }
    @Test fun `failed STOP clear blocks reuse within same process`() {
        process().remember("profile-a", 7, 10, false)
        val broken = VpnRestartJournal({ disk }, { throw IllegalStateException("disk unavailable") })
        assertTrue(runCatching { broken.clear() }.exceptionOrNull() is VpnIntentPersistenceException)
        assertNull(broken.claimRestart(7, 100))
    }

    @Test fun `failed durable remember is typed and does not change desired disk intent`() {
        process().remember("profile-a", 7, 10, false)
        val broken = VpnRestartJournal({ disk }, { throw IllegalStateException("disk unavailable") })
        assertTrue(runCatching { broken.remember("profile-b", 7, 100, true) }
            .exceptionOrNull() is VpnIntentPersistenceException)
        assertEquals("profile-a", disk?.configurationId)
    }
    @Test fun `uncommitted shared preference RAM record is never restored`() {
        process().remember("profile-a", 7, 10, false)
        val broken = VpnRestartJournal({ disk }, { disk = it; error("commit failed") })
        assertTrue(runCatching { broken.remember("profile-b", 7, 100, true) }.isFailure)
        assertNull(broken.claimRestart(7, 101))
    }
}
