package pw.idrug.connections.family

import android.content.Context
import java.net.URI

internal fun familyInviteTokenFromLink(raw: String?): String? = runCatching {
    val uri = URI(raw ?: return null)
    if (uri.scheme != "https" || uri.host != "idrug.pw" || uri.userInfo != null || uri.port !in listOf(-1, 443)) {
        return null
    }
    val match = Regex("/family/join/([A-Za-z0-9_-]{16,256})/?").matchEntire(uri.path) ?: return null
    match.groupValues[1]
}.getOrNull()

class FamilyInviteStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("family_invites", Context.MODE_PRIVATE)

    fun capture(raw: String?): Boolean = synchronized(LOCK) {
        val token = familyInviteTokenFromLink(raw) ?: return false
        prefs.edit().putString("pending_token", token).commit()
    }

    fun pending(): String? = prefs.getString("pending_token", null)

    fun acknowledge(token: String) = synchronized(LOCK) {
        if (pending() == token) prefs.edit().remove("pending_token").commit()
    }

    private companion object { val LOCK = Any() }
}
