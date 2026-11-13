package pw.idrug.connections.account

import kotlinx.coroutines.CancellationException
import org.junit.Assert.assertThrows
import org.junit.Test
import org.junit.Assert.*
import pw.idrug.connections.auth.AccountSession
import pw.idrug.connections.auth.renewedAccountSession

class AccountSessionPolicyTest {
    private fun session(token: String) = AccountSession(token, "login-1", "idrug:user-1")

    @Test fun rejectionOfOldTokenDoesNotExpireRenewedSession() {
        assertThrows(CancellationException::class.java) {
            accountAuthorizationFailure(session("old"), session("new"))
        }
        assertThrows(AccountAuthRequiredException::class.java) {
            accountAuthorizationFailure(session("current"), session("current"))
        }
    }

    @Test fun sameAccountRenewalPreservesGeneration() {
        val before = session("old")
        val updated = renewedAccountSession(before, before, "new", "idrug:user-1") { "new-login" }!!
        assertEquals(before.generation, updated.generation)
        assertEquals("new", updated.token)
        requireSameAccountSession(before, updated)
    }

    @Test fun refreshCannotResurrectLogoutOrOverwriteNewLogin() {
        val before = session("old")
        assertNull(renewedAccountSession(null, before, "new", before.principalId) { "next" })
        assertNull(renewedAccountSession(before.copy(generation = "login-2"), before, "new", before.principalId) { "next" })
    }

    @Test fun changedPrincipalStartsNewGenerationAndRejectsOldResponse() {
        val before = session("old")
        val updated = renewedAccountSession(before, before, "new", "idrug:user-2") { "next" }!!
        assertThrows(CancellationException::class.java) { requireSameAccountSession(before, updated) }
    }

    @Test fun outOfOrderRefreshCannotOverwriteNewerCredential() {
        val before = session("old")
        assertNull(renewedAccountSession(session("newer"), before, "stale", before.principalId) { "next" })
    }

    @Test fun migratingLegacyCredentialBindsVerifiedIdentityWithoutCancellingRequests() {
        val legacy = session("old").copy(principalId = null)
        val updated = renewedAccountSession(legacy, legacy, "new", "idrug:user-1", verifiedLegacyContinuity = true) { "next" }!!
        assertEquals("idrug:user-1", updated.principalId)
        requireSameAccountSession(legacy, updated)
    }

    @Test fun unprovenLegacyIdentityNeverInheritsGeneration() {
        val legacy = session("old").copy(principalId = null)
        val updated = renewedAccountSession(legacy, legacy, "new", "idrug:user-1") { "next" }!!
        assertThrows(CancellationException::class.java) { requireSameAccountSession(legacy, updated) }
    }

    @Test fun matchingSessionAcceptsResponse() {
        requireSameAccountSession(session("old"), session("new"))
    }

    @Test fun signedOutSessionCancelsOldResponse() {
        assertThrows(CancellationException::class.java) {
            requireSameAccountSession(session("old"), null)
        }
    }

    @Test fun anotherAccountCancelsOldResponse() {
        assertThrows(CancellationException::class.java) {
            requireSameAccountSession(session("old"), session("new").copy(generation = "another-login"))
        }
    }
}
