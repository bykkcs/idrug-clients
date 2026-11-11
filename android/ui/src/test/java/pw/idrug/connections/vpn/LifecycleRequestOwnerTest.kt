package pw.idrug.connections.vpn

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.Executors
import org.junit.Assert.*
import org.junit.Test

class LifecycleRequestOwnerTest {
    @Test fun `a restart paused after its optimistic check cannot overwrite newer routing`() {
        val lock = Any()
        val owner = LifecycleRequestOwner(lock)
        val old = owner.incrementAndGet()
        var routing = listOf("old.app")
        val checked = CountDownLatch(1)
        val resume = CountDownLatch(1)
        val executor = Executors.newSingleThreadExecutor()
        try {
            val stale = executor.submit<Boolean> {
                assertEquals(old, owner.get())
                checked.countDown()
                assertTrue(resume.await(2, TimeUnit.SECONDS))
                owner.publishIfCurrent(old) { routing = listOf("old.app") }
            }
            assertTrue(checked.await(2, TimeUnit.SECONDS))
            synchronized(lock) {
                routing = listOf("new.app")
                owner.incrementAndGet()
            }
            resume.countDown()
            assertFalse(stale.get(2, TimeUnit.SECONDS))
            assertEquals(listOf("new.app"), routing)
        } finally {
            resume.countDown()
            executor.shutdownNow()
        }
    }

    @Test fun `an accepted publication finishes before a later request may mutate state`() {
        val lock = Any()
        val owner = LifecycleRequestOwner(lock)
        val request = owner.incrementAndGet()
        var value = "initial"
        assertTrue(owner.publishIfCurrent(request) { value = "current" })
        val newer = owner.incrementAndGet()
        assertFalse(owner.publishIfCurrent(request) { value = "stale" })
        assertTrue(owner.publishIfCurrent(newer) { value = "new" })
        assertEquals("new", value)
    }
}
