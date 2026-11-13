package pw.idrug.connections.play

import android.content.Context

/** Consent is device-local, versioned, and never implied by VPN system permission. */
object PlayConsentStore {
    private const val VERSION = 1
    private fun prefs(context: Context) = context.applicationContext
        .getSharedPreferences("play_privacy_consent", Context.MODE_PRIVATE)

    fun accepted(context: Context): Boolean = prefs(context).getInt("vpn_version", 0) == VERSION
    fun accept(context: Context): Boolean = prefs(context).edit().putInt("vpn_version", VERSION).commit()
}
