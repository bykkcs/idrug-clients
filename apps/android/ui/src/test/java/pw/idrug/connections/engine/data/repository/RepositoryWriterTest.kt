package pw.idrug.connections.engine.data.repository

import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class RepositoryWriterTest {
    @Test fun `slow old snapshot cannot finish after newer snapshot`() {
        val firstStarted = CountDownLatch(1)
        val releaseFirst = CountDownLatch(1)
        val finished = CountDownLatch(1)
        val order = mutableListOf<Int>()
        repositoryWriter.execute {
            firstStarted.countDown()
            check(releaseFirst.await(5, TimeUnit.SECONDS))
            order += 1
        }
        try {
            assertTrue(firstStarted.await(5, TimeUnit.SECONDS))
            repositoryWriter.execute { order += 2; finished.countDown() }
        } finally { releaseFirst.countDown() }
        assertTrue(finished.await(5, TimeUnit.SECONDS))
        assertEquals(listOf(1, 2), order)
    }
}
