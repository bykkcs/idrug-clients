package pw.idrug.connections.home

import java.security.MessageDigest

/** Bind locally cached account identity to the exact bearer session that produced it. */
internal data class CachedAccountSession(
    val userId: String?,
    val subscriptionUrl: String?,
    val displayName: String?
)

internal fun accountSessionFingerprint(token: String): String = MessageDigest
    .getInstance("SHA-256")
    .digest(token.toByteArray(Charsets.UTF_8))
    .joinToString("") { "%02x".format(it.toInt() and 0xff) }

internal fun verifiedCachedAccountSession(
    token: String?,
    storedFingerprint: String?,
    userId: String?,
    subscriptionUrl: String?,
    displayName: String?
): CachedAccountSession? {
    if (token.isNullOrBlank() || storedFingerprint.isNullOrBlank() ||
        accountSessionFingerprint(token) != storedFingerprint || userId.isNullOrBlank()) return null
    return CachedAccountSession(userId, subscriptionUrl, displayName?.takeIf(String::isNotBlank))
}

/** A refreshed token may inherit the cache only when the backend confirms its owner. */
internal fun mayRebindCachedAccountSession(
    oldToken: String?,
    storedFingerprint: String?,
    storedUserId: String?,
    confirmedUserId: String?
): Boolean = !confirmedUserId.isNullOrBlank() && verifiedCachedAccountSession(
    oldToken, storedFingerprint, storedUserId, null, null
)?.userId == confirmedUserId
