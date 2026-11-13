package pw.idrug.connections.connection

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SubscriptionBlockPolicyTest {
    private val active = SubscriptionMetadata(url = "https://example.test/sub", title = "Test")

    @Test fun activeSubscriptionIsNotBlocked() {
        assertFalse(active.blocksConnection)
    }

    @Test fun deviceLimitBlocksConnection() {
        assertTrue(active.copy(deviceLimitBlocked = true).blocksConnection)
    }

    @Test fun accountAccessReasonBlocksConnection() {
        assertTrue(active.copy(
            accountBlockReason = AccountSubscriptionBlockReason.SIGN_IN_REQUIRED
        ).blocksConnection)
    }
}
