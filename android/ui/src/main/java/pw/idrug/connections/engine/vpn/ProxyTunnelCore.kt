package pw.idrug.connections.engine.vpn

import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.xray.LocalProxyCredentials
import pw.idrug.connections.engine.xray.XrayConfigurationOptions

/** One active core owns the authenticated loopback proxy; the service owns TUN/HEV. */
internal interface ProxyTunnelCore {
    val choice: ProxyCoreChoice
    val localCredentials: LocalProxyCredentials
    val isReady: Boolean
    fun start(configuration: ProxyConfiguration, options: XrayConfigurationOptions,
        routingDescriptor: String?, onStarted: () -> Unit, onFailure: (Throwable) -> Unit)
    fun reconfigure(configuration: ProxyConfiguration, options: XrayConfigurationOptions,
        routingDescriptor: String?, quiescePackets: () -> Unit, resumePackets: () -> Unit,
        onComplete: () -> Unit, onFailure: (Throwable) -> Unit)
    fun recoverNetwork(prepareNetwork: () -> Unit, onComplete: () -> Unit, onFailure: (Throwable) -> Unit)
    fun retireIdleTransports() {}
    fun physicalNetworkAvailable(available: Boolean)
    fun stop(onComplete: Runnable)
    fun traffic(): Pair<Long, Long>
    fun localProxyPort(): Int
    fun healthProxyPort(): Int
}
