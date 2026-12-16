package pw.idrug.connections.engine.util

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.atomic.AtomicInteger

class DnsQueryGenerationTest {
    @Test fun `network loss cancels all old DNS work and releases every permit`() = runBlocking {
        val old = DnsQueryGeneration()
        val entered = AtomicInteger()
        val released = AtomicInteger()
        val jobs = (1..32).map { old.launch({ released.incrementAndGet() }) {
            entered.incrementAndGet()
            awaitCancellation()
        } }
        old.retire()
        withTimeout(2000) { jobs.forEach { it.join() } }
        assertEquals(32, released.get())
        val fresh = DnsQueryGeneration()
        val answer = CompletableDeferred<String>()
        fresh.launch({}) { answer.complete("new physical path") }
        assertEquals("new physical path", withTimeout(2000) { answer.await() })
        fresh.retire()
    }

    @Test fun `stale captured generation cannot start DNS after handover`() = runBlocking {
        val old = DnsQueryGeneration()
        old.retire()
        var started = false
        val released = AtomicInteger()
        val job = old.launch({ released.incrementAndGet() }) { started = true }
        withTimeout(2000) { job.join() }
        assertFalse(started)
        assertEquals(1, released.get())
    }
    @Test fun `job is not complete while DNS permit cleanup is still running`() = runBlocking {
        val generation = DnsQueryGeneration()
        val started = CompletableDeferred<Unit>()
        val cleanupEntered = CompletableDeferred<Unit>()
        val releaseCleanup = java.util.concurrent.CountDownLatch(1)
        val released = AtomicInteger()
        val job = generation.launch(onComplete = {
            cleanupEntered.complete(Unit)
            check(releaseCleanup.await(5, java.util.concurrent.TimeUnit.SECONDS))
            released.incrementAndGet()
        }) {
            started.complete(Unit)
            awaitCancellation()
        }
        try {
            withTimeout(2000) { started.await() }
            generation.retire()
            withTimeout(2000) { cleanupEntered.await() }
            assertFalse("Completion must include permit cleanup", job.isCompleted)
        } finally {
            releaseCleanup.countDown()
        }
        withTimeout(2000) { job.join() }
        assertEquals(1, released.get())
    }

}
