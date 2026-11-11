package pw.idrug.connections.vpn.logging

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class DiagnosticJournalStorageTest {
    @get:Rule val folder = TemporaryFolder()

    @Test fun `fixed vocabulary excludes exception text and endpoints`() {
        val event = SafeDiagnosticEvent(
            123L, 456L, DiagnosticProcess.MAIN, DiagnosticSeverity.ERROR,
            DiagnosticEventCode.NETWORK_CALL_FAILURE,
            DiagnosticFailure.from(java.net.UnknownHostException("secret.example.com"))
        )
        val line = event.jsonLine()
        assertTrue(line.contains("\"failure\":\"dns\""))
        assertFalse(line.contains("secret.example.com"))
    }

    @Test fun `journal rotates and clear removes both files`() {
        val directory = folder.newFolder("journal")
        val storage = DiagnosticJournalStorage(directory, DiagnosticProcess.MAIN)
        repeat(7_000) { index ->
            storage.append(SafeDiagnosticEvent(
                index.toLong(), index.toLong(), DiagnosticProcess.MAIN,
                DiagnosticSeverity.INFO, DiagnosticEventCode.VPN_READY
            ))
        }
        assertTrue(storage.snapshot().size <= 2 * DiagnosticJournalStorage.MAX_FILE_BYTES)
        assertTrue(directory.listFiles().orEmpty().size <= 2)
        storage.clear()
        assertTrue(storage.snapshot().isEmpty())
    }
}
