package pw.idrug.connections.connection

enum class WebsiteRoutingMode(val preferenceValue: String) {
    SMART("rule"),
    GLOBAL("global");

    companion object {
        fun fromPreference(value: String?): WebsiteRoutingMode? =
            entries.firstOrNull { it.preferenceValue == value }
    }
}

internal object WebsiteRoutingPreferenceKeys {
    const val OVERLAY_FULL_PROFILE = "smartOverlayFullProfile"
    const val USER_MODE = "userProxyMode"
    const val EFFECTIVE_MODE = "proxyMode"
}

internal fun resolveUserWebsiteRoutingMode(
    storedUserMode: String?,
    legacyEffectiveMode: String?
): WebsiteRoutingMode = WebsiteRoutingMode.fromPreference(storedUserMode)
    ?: WebsiteRoutingMode.fromPreference(legacyEffectiveMode)
    ?: WebsiteRoutingMode.SMART

/**
 * Smart/auto-balancer profiles determine how proxied traffic is delivered across
 * upstream nodes, not which websites use the tunnel. Always honor userMode
 * (which defaults to SMART out of the box).
 */
internal fun effectiveWebsiteRoutingMode(
    userMode: WebsiteRoutingMode,
    @Suppress("UNUSED_PARAMETER") serverManaged: Boolean = false
): WebsiteRoutingMode = userMode
