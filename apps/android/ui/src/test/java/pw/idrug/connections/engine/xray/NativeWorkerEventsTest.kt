package pw.idrug.connections.engine.xray

import org.junit.Assert.*
import org.junit.Test

class NativeWorkerEventsTest {
    @Test fun `old native exit cannot stop successor`() {
        val events = NativeWorkerEvents()
        val results = mutableListOf<Int>()
        val old = events.register { results += it }
        events.exited(old, -1)
        val current = events.register { results += it }
        events.exited(old, -2)
        assertEquals(listOf(-1), results)
        events.exited(current, 0)
        assertEquals(listOf(-1, 0), results)
    }
    @Test fun `second packet owner is rejected until exit`() {
        val events = NativeWorkerEvents()
        val first = events.register {}
        assertThrows(IllegalStateException::class.java) { events.register {} }
        events.exited(first, 0)
        events.register {}
    }
    @Test fun `failed native thread creation cancels only its own registration`() {
        val events = NativeWorkerEvents()
        val failed = events.register { fail("not started") }
        events.cancel(failed)
        var exited = false
        val active = events.register { exited = true }
        events.cancel(failed)
        events.exited(active, 0)
        assertTrue(exited)
    }
}
