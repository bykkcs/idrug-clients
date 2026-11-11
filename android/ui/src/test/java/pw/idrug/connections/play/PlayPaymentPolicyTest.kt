package pw.idrug.connections.play

import org.junit.Assert.*
import org.junit.Test

class PlayPaymentPolicyTest {
    private val permit = PlayPaymentDecision(
        policyVersion = 1, channel = "googleplay", country = "RU", requestId = "request",
        allowed = true, expiresInSeconds = 60, authorization = "one_use_authorization_123"
    )

    @Test fun russianAccountNeedsExplicitMatchingServerGrant() {
        assertTrue(PlayPaymentPolicy.accepts("RU", "request", permit))
        assertFalse(PlayPaymentPolicy.accepts("RU", "different", permit))
        assertFalse(PlayPaymentPolicy.accepts("RU", "request", permit.copy(allowed = false)))
        assertFalse(PlayPaymentPolicy.accepts("RU", "request", PlayPaymentDecision()))
    }

    @Test fun onlyRussianPlayCountryCanShowCheckout() {
        listOf(null, "", "US", "DE", "KZ", "BY", "FI", "ES", "SE", "CH", "ru").forEach {
            assertFalse(PlayPaymentPolicy.purchaseCountryAllowed(it))
        }
        assertTrue(PlayPaymentPolicy.purchaseCountryAllowed("RU"))
    }

    @Test fun missingOrMalformedCountriesAreRejected() {
        listOf(null, "", "ru", "RUS", " RU").forEach {
            assertFalse("country=$it", PlayPaymentPolicy.accepts(it, "request", permit, enforceEligibility = true))
        }
    }

    @Test fun anotherCountryIsDeniedEvenWithMatchingCountryBoundGrant() {
        val kazakhstanPermit = permit.copy(country = "KZ")
        assertFalse(PlayPaymentPolicy.accepts("KZ", "request", kazakhstanPermit))
        assertFalse(PlayPaymentPolicy.accepts("RU", "request", kazakhstanPermit))
        assertFalse(PlayPaymentPolicy.accepts("KZ", "request", permit))
    }

    @Test fun malformedExpiredOrWrongChannelGrantsAreRejected() {
        listOf(
            permit.copy(policyVersion = 2), permit.copy(channel = "sideload"),
            permit.copy(country = "KZ"), permit.copy(expiresInSeconds = 0),
            permit.copy(expiresInSeconds = 121), permit.copy(authorization = ""),
            permit.copy(authorization = "http://payment.example"),
            permit.copy(authorization = "a".repeat(2049))
        ).forEach { assertFalse(PlayPaymentPolicy.accepts("RU", "request", it, enforceEligibility = true)) }
    }

    @Test fun legacyModeCannotEnableForeignCheckout() {
        listOf(null, "", "RU", "KZ", "BY", "US").forEach { country ->
            val response = permit.copy(country = country.orEmpty())
            assertEquals(country == "RU", PlayPaymentPolicy.accepts(country, "request", response, enforceEligibility = false))
            assertFalse(PlayPaymentPolicy.accepts(country, "other", response, enforceEligibility = false))
            assertFalse(PlayPaymentPolicy.accepts(country, "request", response.copy(allowed = false), enforceEligibility = false))
            assertFalse(PlayPaymentPolicy.accepts(country, "request", response.copy(expiresInSeconds = 0), enforceEligibility = false))
            assertFalse(PlayPaymentPolicy.accepts(country, "request", response.copy(authorization = ""), enforceEligibility = false))
            assertFalse(PlayPaymentPolicy.accepts(country, "request", response.copy(channel = "other"), enforceEligibility = false))
        }
    }
}
