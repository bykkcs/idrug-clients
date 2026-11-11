package pw.idrug.connections.connection

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class AccountSubscriptionAccessPolicyTest {
    private val a = "https://idrug.pw/api/v1/users/user-a/sub?token=old"
    private val b = "https://idrug.pw/api/v1/users/user-b/sub?token=new"

    @Test fun loggedOutCacheRequiresSignIn() {
        assertEquals(AccountSubscriptionBlockReason.SIGN_IN_REQUIRED,
            accountSubscriptionBlockReason(a, null, null, false, false))
    }

    @Test fun activeExactSubscriptionUnlocks() {
        assertNull(accountSubscriptionBlockReason(a, "user-a", a, true, true))
    }

    @Test fun expiredOwnersCacheCanBeRenewed() {
        assertEquals(AccountSubscriptionBlockReason.RENEW_REQUIRED,
            accountSubscriptionBlockReason(a, "user-a", null, true, false))
    }

    @Test fun anotherAccountNeverUnlocksOldCache() {
        assertEquals(AccountSubscriptionBlockReason.SIGN_IN_REQUIRED,
            accountSubscriptionBlockReason(a, "user-b", b, true, true))
    }

    @Test fun rotatedTokenNeverUnlocksWithoutFreshSync() {
        assertEquals(AccountSubscriptionBlockReason.SIGN_IN_REQUIRED,
            accountSubscriptionBlockReason(a, "user-a", "$a-new", true, true))
    }

    @Test fun differentAccountCacheIsNotVisible() {
        assertTrue(accountSubscriptionVisible(a, "user-a", a))
        assertFalse(accountSubscriptionVisible(a, "user-b", b))
        assertFalse(accountSubscriptionVisible(a, null, null))
    }

    @Test fun expiredAccountCanSeeItsOwnSavedCache() {
        assertTrue(accountSubscriptionVisible(a, "user-a", null))
        assertFalse(accountSubscriptionVisible(b, "user-a", null))
    }

    @Test fun rotatedSubscriptionDoesNotShowTheOldTokenizedProfile() {
        assertFalse(accountSubscriptionVisible(a, "user-a", "$a-new"))
    }
}
