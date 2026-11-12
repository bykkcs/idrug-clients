package pw.idrug.connections.connection

import org.junit.Assert.*
import org.junit.Test

class SubscriptionRefreshPolicyTest {
    @Test fun `refresh respects both user minimum and provider interval`() {
        assertFalse(SubscriptionRefreshPolicy.isDue(5 * 3_600_000L, 0, 1, 6))
        assertTrue(SubscriptionRefreshPolicy.isDue(6 * 3_600_000L, 0, 1, 6))
        assertFalse(SubscriptionRefreshPolicy.isDue(23 * 3_600_000L, 0, 24, 6))
        assertTrue(SubscriptionRefreshPolicy.isDue(24 * 3_600_000L, 0, 24, 6))
        assertTrue(SubscriptionRefreshPolicy.isDue(1, 10, 1, 6))
        assertEquals(1, SubscriptionRefreshPolicy.interval(-1))
        assertEquals(1, SubscriptionRefreshPolicy.interval(Int.MAX_VALUE))
    }
}
