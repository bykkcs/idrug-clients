package pw.idrug.connections.engine.xray

import android.net.TrafficStats
import android.os.Process
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import android.os.SystemClock
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import libXray.DialerController
import libXray.LibXray
import libXray.NetworkResolver
import pw.idrug.connections.engine.SocketProtector
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.util.DnsCache
import pw.idrug.connections.vpn.logging.IDrugDiagnostics

/** Owns the single process-wide libXray instance and loopback SOCKS endpoint. */
internal class XrayTunnelCore(context: android.content.Context) : pw.idrug.connections.engine.vpn.ProxyTunnelCore {
    override val choice = pw.idrug.connections.engine.vpn.ProxyCoreChoice.XRAY
    override val localCredentials = LocalProxyCredentials.create()
    private val executor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "idrug-xray-core").apply { isDaemon = true }
    }
    private val stopCallbacks = StopCompletionQueue()
    private val json = Json { ignoreUnknownKeys = true }
    private val configurationBuilder = XrayConfigurationBuilder(json)
    private val resources = pw.idrug.connections.engine.data.network.FullProfileResources(
        java.io.File(context.noBackupFilesDir, "full-profile-resources"))
    private val transition = XrayRuntimeTransition()
    @Volatile
    private var runtimeConfig: String? = null

    // Conversion through libXray is deterministic for one outbound but crosses
    // JNI and reparses a share link. Runtime rule/DNS updates reuse it.
    private var runtimeSourceConfiguration: ProxyConfiguration? = null
    private var runtimeProxyOutbound: JsonObject? = null
    private var runtimeResources: AutoCloseable? = null

    @Volatile
    private var localSocksPort: Int = 0
    @Volatile private var healthSocksPort: Int = 0

    @Volatile
    override var isReady: Boolean = false
        private set

    @Volatile
    private var baselineRxBytes: Long = 0L

    @Volatile
    private var baselineTxBytes: Long = 0L

    override fun start(
        configuration: ProxyConfiguration,
        options: XrayConfigurationOptions,
        routingDescriptor: String?,
        onStarted: () -> Unit,
        onFailure: (Throwable) -> Unit
    ) {
        executor.execute {
            var pendingResources: AutoCloseable? = null
            try {
                pendingResources = resources.pin(configuration.fullProfile?.resourcesId)
                XrayAndroidPlatform.ensureRegistered()
                val convertedOutbound = if (configuration.fullProfile == null) convertOutbound(configuration) else null
                val port = reserveLoopbackPort()
                val healthPort = generateSequence { reserveLoopbackPort() }.first { it != port }
                val runtimeConfig = configuration.fullProfile?.let { full ->
                    FullProfileCompiler.build(full, resources.readOrFallback(full.resourcesId), options, port, healthPort,
                        localCredentials, routingDescriptor)
                } ?: configurationBuilder.buildLocalSocks(
                    proxyOutbound = requireNotNull(convertedOutbound),
                    options = options,
                    listenPort = port,
                    routingDescriptor = routingDescriptor,
                    healthPort = healthPort,
                    credentials = localCredentials
                )
                this.runtimeConfig = runtimeConfig
                runtimeSourceConfiguration = configuration
                runtimeProxyOutbound = convertedOutbound
                LibXray.setNetworkDNS(XrayAndroidPlatform.resolver)
                invokeOrThrow(
                    method = "runXray",
                    payload = JsonObject(
                        mapOf("xrayJson" to JsonPrimitive(runtimeConfig))
                    )
                )
                waitForLoopbackListener(port)
                baselineRxBytes = uidRxBytes()
                baselineTxBytes = uidTxBytes()
                localSocksPort = port
                healthSocksPort = healthPort
                isReady = true
                runtimeResources = pendingResources
                pendingResources = null
                IDrugDiagnostics.mark(
                    "xray core ready version=${xrayVersion()} datapath=local-socks port=$port"
                )
                logDnsPolicy(options)
                onStarted()
            } catch (failure: Throwable) {
                isReady = false
                runCatching { invoke("stopXray") }
                runCatching { LibXray.resetDNS() }
                runtimeConfig = null
                runtimeSourceConfiguration = null
                runtimeProxyOutbound = null
                localSocksPort = 0
                runtimeResources?.close()
                runtimeResources = null
                IDrugDiagnostics.error("xray core start failed", failure)
                onFailure(failure)
            } finally {
                pendingResources?.close()
            }
        }
    }

    /**
     * The service lends packet ownership to this serialized executor until its
     * completion latch returns. No old HEV consumer survives a core generation.
     */
    override fun reconfigure(
        configuration: ProxyConfiguration,
        options: XrayConfigurationOptions,
        routingDescriptor: String?,
        quiescePackets: () -> Unit,
        resumePackets: () -> Unit,
        onComplete: () -> Unit,
        onFailure: (Throwable) -> Unit
    ) {
        if (!isReady || stopCallbacks.isStopping()) {
            onFailure(IllegalStateException("Xray is not ready"))
            return
        }
        executor.execute {
            if (!isReady || stopCallbacks.isStopping()) return@execute onFailure(
                IllegalStateException("Xray is stopping")
            )
            val oldConfig = runtimeConfig ?: return@execute onFailure(
                IllegalStateException("Xray runtime config is unavailable")
            )
            var pendingResources: AutoCloseable? = null
            try {
                pendingResources = resources.pin(configuration.fullProfile?.resourcesId)
                val port = localSocksPort
                val cachedSource = runtimeSourceConfiguration
                val convertedOutbound = if (configuration.fullProfile != null) null else if (
                    cachedSource != null && cachedSource.contentEquals(configuration)
                ) {
                    runtimeProxyOutbound ?: convertOutbound(configuration)
                } else {
                    convertOutbound(configuration)
                }
                val newConfig = configuration.fullProfile?.let { full ->
                    FullProfileCompiler.build(full, resources.readOrFallback(full.resourcesId), options, port, healthSocksPort,
                        localCredentials, routingDescriptor)
                } ?: configurationBuilder.buildLocalSocks(
                    proxyOutbound = requireNotNull(convertedOutbound),
                    options = options,
                    listenPort = port,
                    routingDescriptor = routingDescriptor,
                    healthPort = healthSocksPort,
                    credentials = localCredentials
                )
                if (newConfig == oldConfig) {
                    onComplete()
                    return@execute
                }
                transition.replace(
                    quiesce = quiescePackets,
                    activate = {
                        isReady = false
                        invokeOrThrow("stopXray")
                        LibXray.setNetworkDNS(XrayAndroidPlatform.resolver)
                        invokeOrThrow("runXray", JsonObject(mapOf("xrayJson" to JsonPrimitive(newConfig))))
                        waitForLoopbackListener(port)
                        isReady = true
                    },
                    restore = {
                        isReady = false
                        invokeOrThrow("stopXray")
                        LibXray.setNetworkDNS(XrayAndroidPlatform.resolver)
                        invokeOrThrow("runXray", JsonObject(mapOf("xrayJson" to JsonPrimitive(oldConfig))))
                        waitForLoopbackListener(port)
                        isReady = true
                    },
                    resume = resumePackets
                )
                runtimeResources?.close()
                runtimeResources = pendingResources
                pendingResources = null
                runtimeConfig = newConfig
                runtimeSourceConfiguration = configuration
                runtimeProxyOutbound = convertedOutbound
                isReady = true
                IDrugDiagnostics.mark("xray core reconfigured generation=${transition.generation}")
                logDnsPolicy(options)
                onComplete()
            } catch (failure: Throwable) {
                IDrugDiagnostics.error("xray core reconfigure failed", failure)
                if (transition.phase == XrayRuntimeTransition.Phase.FAILED) isReady = false
                if (isReady) IDrugDiagnostics.warn("xray previous config retained")
                onFailure(failure)
            } finally {
                pendingResources?.close()
            }
        }
    }

    override fun recoverNetwork(prepareNetwork: () -> Unit, onComplete: () -> Unit, onFailure: (Throwable) -> Unit) {
        executor.execute {
            try {
                check(!stopCallbacks.isStopping()) { "Xray is stopping" }
                val config = checkNotNull(runtimeConfig) { "Xray runtime is unavailable" }
                isReady = false
                invokeOrThrow("stopXray")
                prepareNetwork()
                LibXray.setNetworkDNS(XrayAndroidPlatform.resolver)
                invokeOrThrow("runXray", JsonObject(mapOf("xrayJson" to JsonPrimitive(config))))
                waitForLoopbackListener(localSocksPort)
                waitForLoopbackListener(healthSocksPort)
                isReady = true
                onComplete()
            } catch (failure: Throwable) {
                isReady = false
                onFailure(failure)
            }
        }
    }

    override fun retireIdleTransports() {
        if (!isReady || stopCallbacks.isStopping()) return
        try {
            executor.execute {
                if (!isReady || stopCallbacks.isStopping()) return@execute
                runCatching { LibXray.closeIdleConnections() }
            }
        } catch (_: Throwable) {
        }
    }

    override fun stop(onStopped: () -> Unit) {
        if (!stopCallbacks.register(onStopped)) return
        executor.execute {
            try {
                isReady = false
                runCatching { invoke("stopXray") }
                runCatching { LibXray.resetDNS() }
                runtimeConfig = null
                runtimeSourceConfiguration = null
                runtimeProxyOutbound = null
                localSocksPort = 0
                healthSocksPort = 0
                baselineRxBytes = 0L
                baselineTxBytes = 0L
                runtimeResources?.close()
                runtimeResources = null
                IDrugDiagnostics.mark("xray core stopped")
            } finally {
                stopCallbacks.completeAll()
            }
        }
    }

    override fun localSocksEndpoint(): InetSocketAddress? {
        val port = localSocksPort
        if (!isReady || port !in 1..65535) return null
        return InetSocketAddress(InetAddress.getLoopbackAddress(), port)
    }

    override fun healthSocksEndpoint(): InetSocketAddress? {
        val port = healthSocksPort
        if (!isReady || port !in 1..65535) return null
        return InetSocketAddress(InetAddress.getLoopbackAddress(), port)
    }

    override fun currentTrafficSnapshot(): Pair<Long, Long> {
        if (!isReady) return 0L to 0L
        val rx = (uidRxBytes() - baselineRxBytes).coerceAtLeast(0L)
        val tx = (uidTxBytes() - baselineTxBytes).coerceAtLeast(0L)
        return rx to tx
    }

    private fun convertOutbound(configuration: ProxyConfiguration): JsonObject {
        if (configuration.outboundProtocol == OutboundProtocol.SOCKS5) {
            return configurationBuilder.buildSocksOutbound(configuration)
        }
        val shareLink = configuration.toUrl()
        val requestJson = JsonObject(mapOf("shareLink" to JsonPrimitive(shareLink))).toString()
        val encodedRequest = android.util.Base64.encodeToString(
            requestJson.toByteArray(Charsets.UTF_8),
            android.util.Base64.NO_WRAP
        )
        val rawResponse = LibXray.convertShareLinksToXrayJson(encodedRequest)
        val decodedResponse = decodeCallResponse(rawResponse)
        val data = decodedResponse["data"] as? JsonObject
            ?: error("LibXray did not return converted configuration data")
        val outbounds = data["outbounds"] as? kotlinx.serialization.json.JsonArray
            ?: error("LibXray conversion did not return outbounds")
        val firstOutbound = outbounds.firstOrNull() as? JsonObject
            ?: error("LibXray conversion returned an empty outbounds array")
        return configurationBuilder.normalizeConvertedOutbound(firstOutbound, configuration)
    }

    private fun invoke(method: String, payload: JsonObject = JsonObject(emptyMap())): JsonObject {
        val encoded = android.util.Base64.encodeToString(
            payload.toString().toByteArray(Charsets.UTF_8),
            android.util.Base64.NO_WRAP
        )
        val rawResponse = when (method) {
            "runXray" -> {
                val request = JsonObject(
                    mapOf(
                        "datDir" to JsonPrimitive(""),
                        "configPath" to JsonPrimitive(
                            payload["xrayJson"]?.jsonPrimitive?.contentOrNull.orEmpty()
                        ),
                        "maxMemory" to JsonPrimitive(0)
                    )
                ).toString()
                val runEncoded = android.util.Base64.encodeToString(
                    request.toByteArray(Charsets.UTF_8),
                    android.util.Base64.NO_WRAP
                )
                LibXray.runXrayFromJSON(runEncoded)
            }
            "stopXray" -> LibXray.stopXray()
            else -> error("Unsupported libXray method: $method")
        }
        return decodeCallResponse(rawResponse)
    }

    private fun invokeOrThrow(
        method: String,
        payload: JsonObject = JsonObject(emptyMap())
    ): JsonObject {
        val response = invoke(method, payload)
        val success = response["success"]?.jsonPrimitive?.booleanOrNull == true
        if (!success) {
            val errorText = response["error"]?.jsonPrimitive?.contentOrNull
                ?: "libXray $method failed"
            throw IllegalStateException(errorText)
        }
        return response
    }

    private fun decodeCallResponse(encoded: String): JsonObject {
        val decoded = String(
            android.util.Base64.decode(encoded, android.util.Base64.DEFAULT),
            Charsets.UTF_8
        )
        return json.parseToJsonElement(decoded).jsonObject
    }

    private fun reserveLoopbackPort(): Int =
        ServerSocket(0, 50, InetAddress.getLoopbackAddress()).use { it.localPort }

    private fun waitForLoopbackListener(port: Int) {
        val deadline = SystemClock.elapsedRealtime() + START_TIMEOUT_MS
        var lastError: Throwable? = null
        while (SystemClock.elapsedRealtime() < deadline) {
            try {
                Socket().use { socket ->
                    socket.connect(
                        InetSocketAddress(InetAddress.getLoopbackAddress(), port),
                        250
                    )
                    return
                }
            } catch (error: Throwable) {
                lastError = error
                Thread.sleep(40)
            }
        }
        throw IllegalStateException(
            "Xray loopback SOCKS listener did not become ready on 127.0.0.1:$port",
            lastError
        )
    }

    private fun xrayVersion(): String = runCatching {
        val response = decodeCallResponse(LibXray.xrayVersion())
        response["data"]?.jsonPrimitive?.contentOrNull ?: "unknown"
    }.getOrDefault("unknown")

    private fun logDnsPolicy(options: XrayConfigurationOptions) {
        IDrugDiagnostics.mark(
            "xray dns policy hijack=${options.dnsHijackEnabled} " +
                "sniff=${options.trafficSniffingEnabled} " +
                "global=${options.globalProxy} " +
                "quicBlock=${options.blockQuicEnabled}"
        )
    }

    private fun uidRxBytes(): Long =
        TrafficStats.getUidRxBytes(Process.myUid()).takeIf { it >= 0L } ?: 0L

    private fun uidTxBytes(): Long =
        TrafficStats.getUidTxBytes(Process.myUid()).takeIf { it >= 0L } ?: 0L

    private companion object {
        private const val START_TIMEOUT_MS = 8_000L
    }
}

private object XrayAndroidPlatform {
    private val registered = AtomicBoolean(false)

    val resolver = object : NetworkResolver {
        override fun lookupIP(network: String?, host: String?): String {
            val target = host?.trim().orEmpty()
            if (target.isEmpty()) return ""
            return runBlocking {
                DnsCache.resolveAll(target)
                    .filter { address ->
                        when (network) {
                            "ip4" -> address.address.size == 4
                            "ip6" -> address.address.size == 16
                            else -> true
                        }
                    }
                    .mapNotNull { it.hostAddress }
                    .distinct()
                    .joinToString("\n")
            }
        }
    }

    private val dialerController = DialerController { fd ->
        SocketProtector.protect(fd.toInt())
    }

    fun ensureRegistered() {
        if (registered.compareAndSet(false, true)) {
            LibXray.registerDialerController(dialerController)
        }
    }
}
