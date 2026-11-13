package pw.idrug.connections.engine.data.network

import kotlinx.serialization.json.JsonObject
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.vpn.ProxyCoreChoice
import pw.idrug.connections.engine.xray.FullProfileCompiler

/** Pure adapter validation before publication. Does not bind ports or start a native core. */
object FullProfileValidation {
    fun validate(profiles: List<ProxyConfiguration>, resources: JsonObject?, coreChoice: ProxyCoreChoice) {
        when (coreChoice) {
            ProxyCoreChoice.XRAY -> profiles.forEach { configuration ->
                configuration.fullProfile?.let { FullProfileCompiler.validate(it, resources) }
            }
        }
    }
}
