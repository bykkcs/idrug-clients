package pw.idrug.connections.vpn

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ConnectionNotificationPublisherTest {
    private val idle = ConnectionNotificationContent("Connected", "Germany · 0 B/s", true, "0 B/s")

    @Test fun `unchanged idle samples do not rebuild or publish notifications`() {
        val publisher = ConnectionNotificationPublisher()
        var buildsAndPosts = 0
        repeat(120) { publisher.publish(idle.copy()) { buildsAndPosts++ } }
        assertEquals(1, buildsAndPosts)
    }

    @Test fun `status profile speed and promoted settings changes reach Android`() {
        val publisher = ConnectionNotificationPublisher()
        var posts = 0
        val contents = listOf(idle,
            idle.copy(title = "Connecting"),
            idle.copy(detail = "Finland"),
            idle.copy(shortText = "1 MB/s"),
            idle.copy(promoted = false, shortText = null))
        contents.forEach { publisher.publish(it) { posts++ } }
        assertEquals(contents.size, posts)
    }

    @Test fun `mandatory foreground promotion is never deduplicated`() {
        val publisher = ConnectionNotificationPublisher()
        var posts = 0
        repeat(2) { publisher.publish(idle, force = true) { posts++ } }
        assertEquals(2, posts)
        publisher.publish(idle) { posts++ }
        assertEquals(2, posts)
    }

    @Test fun `failed publication does not suppress the next retry`() {
        val publisher = ConnectionNotificationPublisher()
        assertTrue(runCatching { publisher.publish(idle) { error("notification service unavailable") } }.isFailure)
        var posts = 0
        publisher.publish(idle) { posts++ }
        assertEquals(1, posts)
    }
}
