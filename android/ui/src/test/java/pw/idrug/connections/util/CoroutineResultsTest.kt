package pw.idrug.connections.util

import kotlinx.coroutines.CancellationException
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class CoroutineResultsTest {
    @Test
    fun `cancellation is rethrown`() {
        val cancellation = CancellationException("cancelled")

        val thrown = try {
            runCatchingPreservingCancellation<Unit> { throw cancellation }
            null
        } catch (failure: CancellationException) {
            failure
        }

        assertSame(cancellation, thrown)
    }

    @Test
    fun `regular failures remain in result`() {
        val failure = IllegalStateException("failed")

        val result = runCatchingPreservingCancellation<Unit> { throw failure }

        assertTrue(result.isFailure)
        assertSame(failure, result.exceptionOrNull())
    }

    @Test
    fun `generic retry catches can preserve cancellation explicitly`() {
        val cancellation = CancellationException("cancelled")

        val thrown = try {
            cancellation.rethrowIfCancellation()
            null
        } catch (failure: CancellationException) {
            failure
        }

        assertSame(cancellation, thrown)
        IllegalStateException("network failure").rethrowIfCancellation()
    }
}
