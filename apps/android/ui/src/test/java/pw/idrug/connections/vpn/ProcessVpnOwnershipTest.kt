package pw.idrug.connections.vpn

import org.junit.Assert.*
import org.junit.Test
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class ProcessVpnOwnershipTest {
    @Test fun `replacement waits for native cleanup and stale finalizer cannot release it`() {
        val ownership = ProcessVpnOwnership()
        val old = Any()
        val replacement = Any()
        assertTrue(ownership.acquire(old) { error("unexpected") })
        var starts = 0
        assertFalse(ownership.acquire(replacement) {
            assertTrue(ownership.acquire(replacement) {})
            starts++
        })
        assertEquals(0, starts)
        ownership.release(old)
        assertEquals(1, starts)
        ownership.release(old)
        assertTrue(ownership.owns(replacement))
    }

    @Test fun `stop cancels waiting start and latest request replaces older one`() {
        val ownership = ProcessVpnOwnership()
        val old = Any()
        val next = Any()
        ownership.acquire(old) {}
        ownership.acquire(next) { error("obsolete START") }
        var started = false
        ownership.acquire(next) { started = true }
        ownership.cancelWait(next)
        ownership.release(old)
        assertFalse(started)
        assertTrue(ownership.acquire(next) {})
    }

    @Test fun `parallel service creations never own global resources together`() {
        val ownership = ProcessVpnOwnership()
        val owner = Any()
        ownership.acquire(owner) {}
        val executor = Executors.newFixedThreadPool(8)
        val queued = CountDownLatch(8)
        val acquired = AtomicInteger()
        repeat(8) {
            executor.execute {
                val candidate = Any()
                assertFalse(ownership.acquire(candidate) {
                    if (ownership.acquire(candidate) {}) acquired.incrementAndGet()
                })
                queued.countDown()
            }
        }
        assertTrue(queued.await(2, TimeUnit.SECONDS))
        ownership.release(owner)
        assertEquals(1, acquired.get())
        executor.shutdownNow()
    }
}
