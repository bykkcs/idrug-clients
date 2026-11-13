package pw.idrug.connections.engine.data.network

import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import okhttp3.OkHttpClient
import pw.idrug.connections.Application
import pw.idrug.connections.engine.data.model.AmneziaWgConfigSupport
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.vpn.IDrugVpnService
import java.net.Inet4Address
import java.util.concurrent.TimeUnit

/** Do not make an active AWG peer roam to a second socket using the same key. */
internal object ActiveAmneziaProbe {
    fun requiresActiveProbe(configuration: ProxyConfiguration): Boolean {
        if (configuration.outboundProtocol != OutboundProtocol.AMNEZIA_WG) return false
        val active = IDrugVpnService.liveInstance?.amneziaConfigurationForProbe ?: return false
        return runCatching {
            AmneziaWgConfigSupport.parseForEngine(requireNotNull(active.amneziaWgConfig)).getInterface().keyPair.privateKey ==
                AmneziaWgConfigSupport.parseForEngine(requireNotNull(configuration.amneziaWgConfig)).getInterface().keyPair.privateKey
        }.getOrDefault(true)
    }

    suspend fun testIfActive(configuration: ProxyConfiguration): LatencyResult? {
        if (configuration.outboundProtocol != OutboundProtocol.AMNEZIA_WG) return null
        val service = IDrugVpnService.liveInstance ?: return null
        val active = service.amneziaConfigurationForProbe ?: return null
        // Testing another AWG profile may reuse the active private key. Fail closed.
        if (active.id != configuration.id || !active.contentEquals(configuration)) {
            val activeKey = AmneziaWgConfigSupport.parseForEngine(requireNotNull(active.amneziaWgConfig)).getInterface().keyPair.privateKey
            val probeKey = AmneziaWgConfigSupport.parseForEngine(requireNotNull(configuration.amneziaWgConfig)).getInterface().keyPair.privateKey
            return if (activeKey != probeKey) null else LatencyResult.Failed
        }
        if (!service.isRunning) return LatencyResult.Failed
        val nonce = service.activeConnectionNonce
        return withContext(Dispatchers.IO) {
            val routes = AmneziaWgConfigSupport.parseForEngine(requireNotNull(active.amneziaWgConfig)).peers.flatMap { it.allowedIps }
            val ipv4 = routes.any { it.mask == 0 && it.address is Inet4Address }
            val ipv6 = routes.any { it.mask == 0 && it.address !is Inet4Address }
            if (!ipv4 && !ipv6) return@withContext LatencyResult.Failed
            val connectivity = Application.get().getSystemService(ConnectivityManager::class.java)
            @Suppress("DEPRECATION")
            val vpn = connectivity.allNetworks.firstOrNull {
                connectivity.getNetworkCapabilities(it)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
            } ?: return@withContext LatencyResult.Failed
            val client = OkHttpClient.Builder()
                .proxy(java.net.Proxy.NO_PROXY)
                .socketFactory(vpn.socketFactory)
                .dns { host -> vpn.getAllByName(host).filter { if (it is Inet4Address) ipv4 else ipv6 } }
                .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
                .callTimeout(ProbeBatchLimits.HTTP_TIMEOUT_SECONDS, TimeUnit.SECONDS).build()
            try {
                val delay = probeHttp(client)
                if (delay > 0 && service.isRunning && service.activeConnectionNonce == nonce) LatencyResult.Success(delay)
                else LatencyResult.Failed
            } finally {
                client.dispatcher.cancelAll()
                client.connectionPool.evictAll()
                client.dispatcher.executorService.shutdown()
            }
        }
    }
}
