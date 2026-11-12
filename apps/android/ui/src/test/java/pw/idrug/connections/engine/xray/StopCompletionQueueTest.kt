package pw.idrug.connections.engine.xray

import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class StopCompletionQueueTest {
    @Test fun `completion drained before queued caller returns still runs once`() {
        val queue = StopCompletionQueue()
        val count = AtomicInteger()
        assertEquals(StopCompletionQueue.Registration.START_STOP, queue.register(Runnable {}))
        val callback = Runnable { count.incrementAndGet() }
        val registration = queue.register(callback)
        queue.complete().forEach(Runnable::run)
        if (registration == StopCompletionQueue.Registration.ALREADY_STOPPED) callback.run()
        assertEquals(1, count.get())
        assertTrue(queue.complete().isEmpty())
    }

    @Test fun `concurrent registrations and completion own every callback exactly once`() {
        val pool = Executors.newFixedThreadPool(4)
        try {
            repeat(100) {
                val queue = StopCompletionQueue()
                queue.register(Runnable {})
                val gate = CountDownLatch(1)
                val counts = List(32) { AtomicInteger() }
                val calls = counts.map { count -> pool.submit {
                    gate.await()
                    val callback = Runnable { count.incrementAndGet() }
                    if (queue.register(callback) == StopCompletionQueue.Registration.ALREADY_STOPPED) callback.run()
                } }
                val completion = pool.submit { gate.await(); queue.complete().forEach(Runnable::run) }
                gate.countDown()
                calls.forEach { it.get(5, TimeUnit.SECONDS) }
                completion.get(5, TimeUnit.SECONDS)
                counts.forEach { assertEquals(1, it.get()) }
            }
        } finally { pool.shutdownNow() }
    }
}
