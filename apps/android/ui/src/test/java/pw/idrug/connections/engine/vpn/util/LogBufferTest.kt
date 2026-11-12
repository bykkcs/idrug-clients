package pw.idrug.connections.engine.util

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import pw.idrug.connections.vpn.logging.IDrugLogger

class LogBufferTest {
    @Before
    fun setUp() {
        LogBuffer.clear()
    }

    @After
    fun tearDown() {
        LogBuffer.clear()
    }

    @Test
    fun `entries survive for at least thirty minutes`() {
        val now = 1_800_000_000_000L
        LogBuffer.appendAt(
            message = "switchVpn begin",
            level = IDrugLogger.Level.info,
            nowMillis = now - LogBuffer.MINIMUM_RETENTION_SECONDS * 1_000L
        )

        assertEquals(1, LogBuffer.fetchLogsAt(now).size)
    }

    @Test
    fun `ring never exceeds production cap and keeps newest events`() {
        val now = 1_800_000_000_000L
        repeat(LogBuffer.MAXIMUM_ENTRIES + 25) { index ->
            LogBuffer.appendAt(
                message = "event-$index",
                level = IDrugLogger.Level.info,
                nowMillis = now + index
            )
        }

        val entries = LogBuffer.fetchLogsAt(now + LogBuffer.MAXIMUM_ENTRIES + 25)
        assertTrue(entries.size <= LogBuffer.MAXIMUM_ENTRIES)
        assertFalse(entries.any { it.message == "event-0" })
        assertEquals("event-${LogBuffer.MAXIMUM_ENTRIES + 24}", entries.last().message)
    }

    @Test
    fun `individual messages are bounded in memory`() {
        val oversized = "x".repeat(LogBuffer.MAXIMUM_MESSAGE_CHARS + 100)

        LogBuffer.appendAt(oversized, IDrugLogger.Level.warning, 1L)

        assertEquals(
            LogBuffer.MAXIMUM_MESSAGE_CHARS,
            LogBuffer.fetchLogsAt(1L).single().message.length
        )
    }
}
