package pw.idrug.connections.vpn

import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.*
import org.junit.Test

class NativeTransitionCompletionTest {
    @Test fun `timeout forbids resume but still accepts a single late cleanup completion`() {
        val calls = AtomicInteger()
        val operation = NativeTransitionCompletion { calls.incrementAndGet() }
        assertFalse(operation.await(1, TimeUnit.MILLISECONDS))
        assertThrows(IllegalStateException::class.java) { operation.requireCurrent(true) }
        assertEquals(0, calls.get())
        val failure = IllegalStateException("late native failure")
        operation.finish(failure)
        operation.finish()
        assertEquals(1, calls.get())
        assertSame(failure, operation.failure)
        assertTrue(operation.abandoned)
    }
    @Test fun `completion before wait keeps resource publication valid`() {
        val operation = NativeTransitionCompletion {}
        operation.finish()
        assertTrue(operation.await(1, TimeUnit.MILLISECONDS))
        operation.requireCurrent(true)
        assertFalse(operation.abandoned)
    }
    @Test fun `new lifecycle command forbids old native publication`() {
        val operation = NativeTransitionCompletion {}
        assertThrows(IllegalStateException::class.java) { operation.requireCurrent(false) }
    }
    @Test fun `interrupted wait releases lifecycle worker without granting new ownership`() {
        val operation = NativeTransitionCompletion {}
        Thread.currentThread().interrupt()
        try {
            assertFalse(operation.await(1, TimeUnit.DAYS))
            assertTrue(operation.abandoned)
            assertTrue(Thread.currentThread().isInterrupted)
        } finally { Thread.interrupted() }
    }
}
