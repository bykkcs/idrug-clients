package pw.idrug.connections.engine.data.network

import android.app.Service
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.*
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.sync.withPermit
import kotlinx.serialization.json.*
import libXray.LibXray
import pw.idrug.connections.engine.SocketProtector
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.data.model.AmneziaWgConfigSupport
import pw.idrug.connections.engine.util.DnsCache
import pw.idrug.connections.engine.xray.*

/** One disposable process, one Xray core per batch. Never touches the active VPN. */
class ConfigurationProbeService : Service() {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val busy = AtomicBoolean(false)
    private val messenger = Messenger(Handler(Looper.getMainLooper()) { message ->
        if (message.what == 0) {
            val recipient = message.replyTo
            runCatching { recipient?.send(Message.obtain().apply {
                what = 0; arg2 = android.os.Process.myPid(); replyTo = recipient
            }) }
            return@Handler true
        }
        if (message.what == 2) {
            // Synchronous Go calls cannot be cancelled by a Kotlin Job. This
            // closes all probe sockets, not the app's or active VPN's process.
            android.os.Process.killProcess(android.os.Process.myPid())
            return@Handler true
        }
        if (message.what != 1) return@Handler true
        val reply = message.replyTo ?: return@Handler true
        @Suppress("DEPRECATION")
        val descriptor = message.data.getParcelable<ParcelFileDescriptor>("configurations") ?: return@Handler true
        val physicalNetworkHandle = message.data.takeIf { it.containsKey("physicalNetworkHandle") }
            ?.getLong("physicalNetworkHandle")
        if (!busy.compareAndSet(false, true)) {
            descriptor.close()
            runCatching { reply.send(Message.obtain().apply { what = 3 }) }
            return@Handler true
        }
        scope.launch {
            try {
                val payload = ParcelFileDescriptor.AutoCloseInputStream(descriptor).use { input ->
                    require(descriptor.statSize in 1L..ProbeBatchLimits.MAX_BATCH_BYTES.toLong())
                    input.readBytes().toString(Charsets.UTF_8)
                }
                val configurations = Json.decodeFromString<List<ProxyConfiguration>>(payload)
                require(configurations.size in 1..ProbeBatchLimits.MAX_CONFIGS)
                probeBatch(configurations, physicalNetworkHandle) { index, delay ->
                    runCatching { reply.send(Message.obtain().apply {
                        what = 1; arg1 = delay; arg2 = index
                    }) }
                }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (_: ProbeNetworkUnavailable) { runCatching { reply.send(Message.obtain().apply { what = 4 }) } }
            catch (_: Exception) { /* Client marks only outstanding results as failed. */ }
            finally {
                busy.set(false)
                runCatching { reply.send(Message.obtain().apply { what = 3 }) }
            }
        }
        true
    })

    override fun onBind(intent: Intent?) = messenger.binder
    override fun onDestroy() { scope.cancel(); super.onDestroy() }

    private suspend fun probeBatch(
        configurations: List<ProxyConfiguration>,
        physicalNetworkHandle: Long?,
        publish: (Int, Int) -> Unit
    ) {
        val connectivity = getSystemService(ConnectivityManager::class.java)
        val active = connectivity.activeNetwork
        val activeCaps = active?.let(connectivity::getNetworkCapabilities)
        val physicalTransports = listOf(NetworkCapabilities.TRANSPORT_WIFI,
            NetworkCapabilities.TRANSPORT_ETHERNET, NetworkCapabilities.TRANSPORT_CELLULAR)
        @Suppress("DEPRECATION")
        val networks = connectivity.allNetworks.mapNotNull { candidate ->
            connectivity.getNetworkCapabilities(candidate)?.let { candidate to it }
        }.sortedWith(compareByDescending<Pair<android.net.Network, NetworkCapabilities>> { (_, caps) ->
            physicalTransports.any { activeCaps?.hasTransport(it) == true && caps.hasTransport(it) }
        }.thenByDescending { (_, caps) -> caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) })
            .map { it.first }
        // Android may expose a standby cellular network that rejects this UID with EPERM.
        // Prefer the active transport and verify permission before scheduling a batch.
        val network = (listOfNotNull(active) + networks).distinct().firstOrNull { candidate ->
            if (physicalNetworkHandle != null && candidate.networkHandle != physicalNetworkHandle) return@firstOrNull false
            val caps = connectivity.getNetworkCapabilities(candidate) ?: return@firstOrNull false
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) &&
                runCatching { java.net.DatagramSocket().use { candidate.bindSocket(it) } }.isSuccess
        } ?: throw ProbeNetworkUnavailable()
        DnsCache.initialize(this)
        DnsCache.setUnderlyingNetwork(network)
        SocketProtector.setProtector(
            fdFn = { fd -> runCatching {
                ParcelFileDescriptor.fromFd(fd).use { network.bindSocket(it.fileDescriptor) }
                true
            }.getOrDefault(false) },
            socketFn = { socket -> runCatching { network.bindSocket(socket); true }.getOrDefault(false) },
            datagramFn = { socket -> runCatching { network.bindSocket(socket); true }.getOrDefault(false) }
        )
        try {
            val caPem = trustedRoots()
            val (awg, xray) = configurations.withIndex().partition { it.value.outboundProtocol == OutboundProtocol.AMNEZIA_WG }
            coroutineScope {
                launch {
                    try { probeXray(xray, caPem, publish) }
                    catch (cancelled: CancellationException) { throw cancelled }
                    catch (_: Exception) { xray.forEach { publish(it.index, -1) } }
                }
                // Two private AWG stacks at most. Reused keys are serialized so
                // probes cannot cause a peer to roam between competing sockets.
                val permits = Semaphore(2)
                val keyLocks = mutableMapOf<String, Mutex>()
                // The Binder contract caps the complete native session at 32
                // configs. Keep all AWG waiters together so one core session
                // does not run longer than the client's bounded deadline.
                for (batch in awg.chunked(ProbeBatchLimits.MAX_CONFIGS)) {
                    coroutineScope {
                        for ((index, configuration) in batch) {
                            val key = runCatching {
                                AmneziaWgConfigSupport.parseForEngine(requireNotNull(configuration.amneziaWgConfig))
                                    .getInterface().keyPair.privateKey.toBase64()
                            }.getOrNull()
                            if (key == null) { publish(index, -1); continue }
                            val keyLock = keyLocks.getOrPut(key) { Mutex() }
                            launch {
                                val delay = try {
                                    keyLock.withLock { permits.withPermit { probeAmnezia(configuration, caPem) } }
                                } catch (cancelled: CancellationException) { throw cancelled }
                                catch (_: Exception) { -1 }
                                publish(index, delay)
                            }
                        }
                    }
                }
            }
        } finally {
            runCatching { LibXray.resetDNS() }
            SocketProtector.clearProtector()
            DnsCache.setUnderlyingNetwork(null)
        }
    }

    private fun probeXray(entries: List<IndexedValue<ProxyConfiguration>>, caPem: String, publish: (Int, Int) -> Unit) {
        if (entries.isEmpty()) return
        XrayAndroidPlatform.ensureRegistered()
        LibXray.setNetworkDNS(XrayAndroidPlatform.resolver)
        val prefs = getSharedPreferences(pw.idrug.connections.storage.IDrugPreferences.ENGINE, MODE_PRIVATE)
        val muxRule = pw.idrug.connections.connection.SystemTrafficRule.MUX
        val xudpRule = pw.idrug.connections.connection.SystemTrafficRule.XUDP
        val mux = prefs.getBoolean(muxRule.preferenceKey, muxRule.defaultEnabled)
        val builder = XrayConfigurationBuilder()
        val valid = entries.flatMap { entry ->
            val configuration = entry.value
            val configs = runCatching {
                configuration.fullProfile?.let { full ->
                    FullProfileProbePlan.outbounds(full).map { outbound ->
                        val tagged = JsonObject(outbound + ("tag" to JsonPrimitive("proxy")))
                        buildJsonObject { put("outbounds", JsonArray(listOf(tagged))) }.toString()
                    }
                } ?: listOf(builder.buildProbe(XrayOutboundConverter.convert(configuration), XrayConfigurationOptions(
                    tunFd = -1, mtu = 1400, ipv6Enabled = false,
                    dnsHijackEnabled = false, trafficSniffingEnabled = false,
                    blockQuicEnabled = false, globalProxy = true,
                    muxEnabled = mux, xudpEnabled = mux && prefs.getBoolean(xudpRule.preferenceKey, xudpRule.defaultEnabled),
                    muxCompatible = configuration.outboundProtocol == OutboundProtocol.VLESS &&
                        configuration.transport != "xhttp" && !configuration.flow.orEmpty().contains("vision", ignoreCase = true)
                )))
            }.getOrDefault(emptyList())
            if (configs.isEmpty()) publish(entry.index, -1)
            configs.map { entry.index to it }
        }
        val results = valid.groupingBy { it.first }.eachCount().mapValues { ProbeResultAccumulator(it.value) }
        val resultLock = Any()
        for (batch in valid.chunked(32)) {
            val completed = BooleanArray(batch.size)
            val payload = buildJsonObject {
                put("configs", JsonArray(batch.map { JsonPrimitive(it.second) })); put("caPem", caPem)
            }.toString()
            LibXray.probeXrayBatch(payload, object : libXray.ProbeTrafficListener {
                override fun onResult(index: Long, milliseconds: Long) {
                    if (index < 0 || index >= batch.size) return
                    synchronized(resultLock) {
                        if (completed[index.toInt()]) return
                        completed[index.toInt()] = true
                        val parent = batch[index.toInt()].first
                        val value = milliseconds.takeIf { it in 1..Int.MAX_VALUE.toLong() }?.toInt() ?: -1
                        results.getValue(parent).accept(value)?.let { publish(parent, it) }
                    }
                }
            })
        }
    }

    private suspend fun probeAmnezia(configuration: ProxyConfiguration, caPem: String): Int {
        val parsed = AmneziaWgConfigSupport.parseForEngine(requireNotNull(configuration.amneziaWgConfig))
        var normalized = parsed.toAwgQuickString()
        for (peer in parsed.peers) {
            val endpoint = peer.endpoint.orElse(null) ?: continue
            val ip = DnsCache.resolveAllAsync(endpoint.host, 4_000L, requireUnderlyingNetwork = true).firstOrNull() ?: return -1
            val address = if (':' in ip) "[$ip]" else ip
            normalized = normalized.replace(endpoint.toString(), "$address:${endpoint.port}")
        }
        val ready = AmneziaWgConfigSupport.parseForEngine(normalized)
        val awgInterface = ready.getInterface()
        val dns = awgInterface.dnsServers.filterIsInstance<java.net.Inet4Address>().mapNotNull { it.hostAddress }.ifEmpty { listOf("1.1.1.1") }
        val payload = buildJsonObject {
            put("config", ready.toAwgUserspaceString().replace(Regex("(?m)^listen_port=.*$"), "listen_port=0"))
            put("addresses", JsonArray(awgInterface.addresses.filter { it.address is java.net.Inet4Address }.map { JsonPrimitive(it.address.hostAddress) }))
            put("dns", JsonArray(dns.map(::JsonPrimitive)))
            put("caPem", caPem)
        }.toString()
        return LibXray.probeAmneziaWG(payload, object : libXray.ProbeSocketController {
            override fun protectFd(fd: Long): Boolean = fd in 0..Int.MAX_VALUE.toLong() && SocketProtector.protect(fd.toInt())
        }).toInt()
    }

    private fun trustedRoots(): String {
        val trust = javax.net.ssl.TrustManagerFactory.getInstance(javax.net.ssl.TrustManagerFactory.getDefaultAlgorithm())
        trust.init(null as java.security.KeyStore?)
        val roots = trust.trustManagers.filterIsInstance<javax.net.ssl.X509TrustManager>().flatMap { it.acceptedIssuers.toList() }
        check(roots.isNotEmpty())
        return roots.joinToString("\n") {
            "-----BEGIN CERTIFICATE-----\n" + android.util.Base64.encodeToString(it.encoded, android.util.Base64.NO_WRAP) + "\n-----END CERTIFICATE-----"
        }
    }
}
