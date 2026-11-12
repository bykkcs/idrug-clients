package pw.idrug.connections.referral

import android.content.Context
import java.net.URI
import java.util.Locale

internal fun referralCodeFromLink(raw: String?): String? = runCatching {
    val uri = URI(raw ?: return null)
    if (uri.scheme != "https" || uri.host != "idrug.pw" || uri.userInfo != null ||
        uri.port !in listOf(-1, 443)) return null
    val match = Regex("/r/([A-Za-z0-9]{4,24})/?").matchEntire(uri.path) ?: return null
    match.groupValues[1].uppercase(Locale.ROOT)
}.getOrNull()

class ReferralStore(context: Context) {
    private val prefs = context.applicationContext.getSharedPreferences("referrals", Context.MODE_PRIVATE)

    fun capture(raw: String?): Boolean = synchronized(LOCK) {
        val code = referralCodeFromLink(raw) ?: return false
        // Preserve the first pending invitation; a later link must not overwrite it.
        if (pending() != null) return false
        prefs.edit().putString("pending_code", code).commit()
    }

    fun pending(): String? = prefs.getString("pending_code", null)

    fun acknowledge(code: String) = synchronized(LOCK) {
        if (pending() == code) prefs.edit().remove("pending_code").commit()
    }

    private companion object { val LOCK = Any() }
}
