package pw.idrug.connections.engine.vpn

enum class ProxyCoreChoice(val preference: String) {
    XRAY("xray");
    companion object {
        const val PREFERENCE = "proxyCore"
        // Legacy "mihomo" and unknown values migrate to the supported core.
        fun fromPreference(value: String?) = entries.firstOrNull { it.preference == value } ?: XRAY
    }
}
