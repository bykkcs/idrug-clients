package pw.idrug.connections.play

import kotlinx.serialization.Serializable

/** External checkout is available only for a verified RU Play country. */
object PlayPaymentPolicy {
    const val ENFORCE_ELIGIBILITY = true
    const val VERSION = 1
    const val MAX_PERMIT_SECONDS = 120

    fun validPlayCountry(country: String?): Boolean =
        country != null && country.length == 2 && country.all { it in 'A'..'Z' }

    fun purchaseCountryAllowed(country: String?): Boolean = country == "RU"

    fun accepts(country: String?, requestId: String, response: PlayPaymentDecision,
                enforceEligibility: Boolean = ENFORCE_ELIGIBILITY): Boolean =
        purchaseCountryAllowed(country) && response.country == "RU" &&
            (!enforceEligibility || validPlayCountry(country)) &&
            response.policyVersion == VERSION && response.channel == "googleplay" &&
            response.requestId == requestId && response.allowed &&
            response.expiresInSeconds in 1..MAX_PERMIT_SECONDS &&
            response.authorization.matches(Regex("[A-Za-z0-9._~-]{16,2048}"))
}

@Serializable
data class PlayPaymentDecision(
    val policyVersion: Int = 0,
    val channel: String = "",
    val country: String = "",
    val requestId: String = "",
    val allowed: Boolean = false,
    val expiresInSeconds: Int = 0,
    val authorization: String = ""
)
