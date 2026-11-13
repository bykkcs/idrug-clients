package pw.idrug.connections.engine.data.network

import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.CancellationException
import pw.idrug.connections.engine.data.model.ProxyConfiguration

sealed class LatencyResult {
    data object Testing : LatencyResult()
    data class Success(val ms: Int) : LatencyResult()
    data object Insecure : LatencyResult()
    data object Failed : LatencyResult()
}

/** Success means verified HTTPS traffic; milliseconds are an HTTP-derived estimate. */
object LatencyTester {
    suspend fun test(config: ProxyConfiguration): LatencyResult = try {
        ConfigurationProbeClient.test(config)
    } catch (cancelled: CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        LatencyResult.Failed
    }

    // Credentials and transports differ even on one server. Never share results by IP.
    fun testAll(
        configurations: List<ProxyConfiguration>,
        physicalNetworkHandle: Long? = null
    ): Flow<Pair<java.util.UUID, LatencyResult>> =
        ConfigurationProbeClient.testAll(configurations, physicalNetworkHandle)
}
