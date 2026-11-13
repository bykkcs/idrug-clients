package pw.idrug.connections.play

import org.junit.Assert.*
import org.junit.Test

class PaymentVisibilityRefreshPolicyTest {
    @Test fun temporaryFailureCanRetryWithoutLogout() {
        val policy = PaymentVisibilityRefreshPolicy()
        assertTrue(policy.shouldRefresh(0))
        policy.completed(PaymentVisibility.UNAVAILABLE, 100)
        assertFalse(policy.shouldRefresh(30_099))
        assertTrue(policy.shouldRefresh(30_100))
    }
    @Test fun authoritativeDenialIsCachedButNotForever() {
        val policy = PaymentVisibilityRefreshPolicy()
        policy.completed(PaymentVisibility.DENIED, 0)
        assertFalse(policy.shouldRefresh(30_000))
        assertTrue(policy.shouldRefresh(300_000))
        policy.completed(PaymentVisibility.VISIBLE, 300_000)
        policy.reset()
        assertTrue(policy.shouldRefresh(300_000))
    }
}
