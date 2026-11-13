package pw.idrug.connections.connection

import java.net.URI

/** Server-issued subscription URL is an account credential, not a portable profile ID. */
internal fun accountSubscriptionBlockReason(
    storedUrl: String,
    currentAccountId: String?,
    currentUrl: String?,
    signedIn: Boolean,
    active: Boolean
): AccountSubscriptionBlockReason? {
    if (!signedIn) return AccountSubscriptionBlockReason.SIGN_IN_REQUIRED
    if (active && storedUrl == currentUrl) return null

    val storedOwner = runCatching {
        Regex("/api/v1/users/([^/]+)/sub/?$").find(URI(storedUrl).path)?.groupValues?.get(1)
    }.getOrNull()
    if (!currentAccountId.isNullOrBlank() && storedOwner == currentAccountId) {
        return if (active) AccountSubscriptionBlockReason.SIGN_IN_REQUIRED
        else AccountSubscriptionBlockReason.RENEW_REQUIRED
    }
    if (!active && storedUrl == currentUrl) return AccountSubscriptionBlockReason.RENEW_REQUIRED
    return AccountSubscriptionBlockReason.SIGN_IN_REQUIRED
}

/** Account caches remain on disk, but only the current (or last signed-out) account is shown. */
internal fun accountSubscriptionVisible(
    storedUrl: String,
    accountId: String?,
    subscriptionUrl: String?
): Boolean {
    if (!subscriptionUrl.isNullOrBlank()) return storedUrl == subscriptionUrl
    if (accountId.isNullOrBlank()) return false
    val storedOwner = runCatching {
        Regex("/api/v1/users/([^/]+)/sub/?$").find(URI(storedUrl).path)?.groupValues?.get(1)
    }.getOrNull()
    return storedOwner == accountId
}
