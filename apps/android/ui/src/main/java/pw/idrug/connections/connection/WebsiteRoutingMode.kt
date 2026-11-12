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
    const val USER_MODE = "userProxyMode"
    const val EFFECTIVE_MODE = "proxyMode"
}

internal fun resolveUserWebsiteRoutingMode(
    storedUserMode: String?,
    legacyEffectiveMode: String?
): WebsiteRoutingMode = WebsiteRoutingMode.fromPreference(storedUserMode)
    ?: WebsiteRoutingMode.fromPreference(legacyEffectiveMode)
    ?: WebsiteRoutingMode.SMART

internal fun effectiveWebsiteRoutingMode(
    userMode: WebsiteRoutingMode,
    serverManaged: Boolean
): WebsiteRoutingMode = if (serverManaged) WebsiteRoutingMode.GLOBAL else userMode
