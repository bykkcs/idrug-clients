package pw.idrug.connections.vpn

import android.content.Context
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

internal class VpnRestartStore(context: Context) {
    private val preferences = context.getSharedPreferences("vpn_restart_intent", Context.MODE_PRIVATE)
    val journal = VpnRestartJournal(
        read = { preferences.getString("desired", null)?.let {
            runCatching { Json.decodeFromString<VpnRestartRecord>(it) }.getOrNull()
        } },
        write = {
            check(preferences.edit().putString("desired", it?.let(Json::encodeToString)).commit()) {
                "Unable to persist VPN restart intent"
            }
        }
    )
}
