package pw.idrug.connections.vpn.logging

import pw.idrug.connections.engine.util.LogBuffer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeFalse
import org.junit.Before
import org.junit.Test
import pw.idrug.connections.BuildConfig

class IDrugDiagnosticsReleaseTest {
    private var previousSink: ((String, IDrugLogger.Level) -> Unit)? = null
    private var previouslyEnabled: Boolean = false

    @Before
    fun setUp() {
        previousSink = IDrugLogger.logSink
        previouslyEnabled = IDrugDiagnostics.isEnabled()
        IDrugLogger.logSink = null
        IDrugDiagnostics.setEnabled(false)
    }

    @After
    fun tearDown() {
        IDrugDiagnostics.setEnabled(false)
        if (previouslyEnabled) {
            IDrugDiagnostics.setEnabled(true)
            LogBuffer.clear()
        }
        IDrugLogger.logSink = previousSink
    }

    @Test
    fun `release diagnostics default to disabled`() {
        assumeFalse(BuildConfig.DEBUG)

        assertFalse(IDrugDiagnostics.isEnabled())
        IDrugDiagnostics.mark("startVpn begin")
        IDrugDiagnostics.mark("switchVpn begin")
        IDrugDiagnostics.warn("stopVpn requested")

        assertTrue(LogBuffer.fetchLogs().isEmpty())
    }

    @Test
    fun `opt in captures initial marker and lifecycle events without a logger sink`() {
        assumeFalse(BuildConfig.DEBUG)

        IDrugDiagnostics.setEnabled(true)
        IDrugDiagnostics.mark("startVpn begin")
        IDrugDiagnostics.mark("switchVpn begin")
        IDrugDiagnostics.warn("stopVpn requested")

        val entries = LogBuffer.fetchLogs()
        assertEquals(4, entries.size)
        assertEquals("[iDrugDiag] service monitoring started", entries[0].message)
        assertTrue(entries[1].message.contains("startVpn begin"))
        assertTrue(entries[2].message.contains("switchVpn begin"))
        assertTrue(entries[3].message.contains("stopVpn requested"))
    }

    @Test
    fun `disabling clears ring and blocks subsequent events`() {
        assumeFalse(BuildConfig.DEBUG)

        IDrugDiagnostics.setEnabled(true)
        IDrugDiagnostics.mark("switchVpn begin")
        IDrugDiagnostics.setEnabled(false)
        IDrugDiagnostics.warn("stopVpn requested")

        assertFalse(IDrugDiagnostics.isEnabled())
        assertTrue(LogBuffer.fetchLogs().isEmpty())
    }
}
