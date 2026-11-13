package pw.idrug.connections.engine.util

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.Callable
import java.util.concurrent.Executors

class DnsCacheBoundedLruTest {

    @Test
    fun uniqueInsertBurstNeverExceedsCapacity() {
        val cache = BoundedLruCache<Int, String>(256)

        repeat(10_000) { cache[it] = "address-$it" }

        assertEquals(256, cache.sizeForTest())
        assertFalse(cache.containsForTest(0))
        assertTrue(cache.containsForTest(9_999))
    }

    @Test
    fun readsRefreshAccessOrder() {
        val cache = BoundedLruCache<Int, String>(3)
        cache[1] = "one"
        cache[2] = "two"
        cache[3] = "three"

        assertEquals("one", cache[1])
        cache[4] = "four"

        assertTrue(cache.containsForTest(1))
        assertFalse(cache.containsForTest(2))
        assertEquals(3, cache.sizeForTest())
    }

    @Test
    fun concurrentReadersAndWritersPreserveHardBound() {
        val cache = BoundedLruCache<Int, String>(256)
        val executor = Executors.newFixedThreadPool(8)
        try {
            val tasks = (0 until 8).map { worker ->
                Callable {
                    repeat(2_000) { index ->
                        val key = worker * 2_000 + index
                        cache[key] = "address-$key"
                        cache[key]
                    }
                }
            }
            executor.invokeAll(tasks).forEach { it.get() }
        } finally {
            executor.shutdownNow()
        }

        assertEquals(256, cache.sizeForTest())
    }

    @Test(expected = IllegalArgumentException::class)
    fun rejectsNonPositiveCapacity() {
        BoundedLruCache<Int, String>(0)
    }
}
