package pw.idrug.connections.home

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import pw.idrug.connections.connection.accountSubscriptionVisible

class CachedAccountSessionTest {
    private val ownerUrl = "https://idrug.pw/api/v1/users/owner/sub?token=private"

    @Test fun slowAccountResponseKeepsVerifiedIdentityAvailable() {
        val saved = verifiedCachedAccountSession(
            "current-token", accountSessionFingerprint("current-token"),
            "owner", ownerUrl, "Имя пользователя"
        )
        assertEquals("owner", saved?.userId)
        assertEquals(ownerUrl, saved?.subscriptionUrl)
        assertEquals("Имя пользователя", saved?.displayName)
        assertTrue(accountSubscriptionVisible(ownerUrl, saved?.userId, saved?.subscriptionUrl))
        assertFalse(accountSubscriptionVisible(
            "https://idrug.pw/api/v1/users/another/sub", saved?.userId, saved?.subscriptionUrl
        ))
    }

    @Test fun changedSessionNeverSeesPreviousAccountCache() {
        assertNull(verifiedCachedAccountSession(
            "new-token", accountSessionFingerprint("old-token"),
            "owner", ownerUrl, "Имя пользователя"
        ))
    }

    @Test fun unboundLegacyCacheRequiresOnlineVerificationOnce() {
        assertNull(verifiedCachedAccountSession("current-token", null, "owner", ownerUrl, "Имя"))
        assertNull(verifiedCachedAccountSession(null, accountSessionFingerprint("current-token"),
            "owner", ownerUrl, "Имя"))
    }

    @Test fun backendConfirmedSameUserCanKeepCacheAcrossTokenRotation() {
        val oldFingerprint = accountSessionFingerprint("old-token")
        assertTrue(mayRebindCachedAccountSession("old-token", oldFingerprint, "owner", "owner"))
        assertFalse(mayRebindCachedAccountSession("old-token", oldFingerprint, "owner", "another"))
        assertFalse(mayRebindCachedAccountSession("other-token", oldFingerprint, "owner", "owner"))
        assertFalse(mayRebindCachedAccountSession("old-token", oldFingerprint, "owner", null))
    }
}
