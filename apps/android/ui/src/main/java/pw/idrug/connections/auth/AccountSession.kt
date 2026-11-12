package pw.idrug.connections.auth

import kotlinx.serialization.Serializable

/** A login incarnation survives credential renewal, but never logout or a new login. */
@Serializable
data class AccountSession(
    val token: String,
    val generation: String,
    val principalId: String? = null,
) {
    override fun toString(): String = "AccountSession(redacted)"
}

internal fun renewedAccountSession(
    current: AccountSession?,
    expected: AccountSession,
    token: String,
    verifiedPrincipalId: String?,
    verifiedLegacyContinuity: Boolean = false,
    newGeneration: () -> String,
): AccountSession? {
    // Also reject an older concurrent refresh. A delayed response cannot resurrect a logout.
    val active = current ?: return null
    if (active != expected) return null
    val samePrincipal = if (active.principalId == null) {
        verifiedLegacyContinuity && verifiedPrincipalId != null
    } else verifiedPrincipalId == null || active.principalId == verifiedPrincipalId
    return AccountSession(
        token = token,
        generation = if (samePrincipal) active.generation else newGeneration(),
        principalId = verifiedPrincipalId ?: active.principalId,
    )
}

internal fun sameAccountSession(expected: AccountSession, current: AccountSession?): Boolean =
    current != null && expected.generation == current.generation
