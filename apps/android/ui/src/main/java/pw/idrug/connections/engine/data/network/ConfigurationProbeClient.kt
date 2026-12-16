package pw.idrug.connections.engine.data.network

import android.content.*
import android.os.*
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import pw.idrug.connections.Application
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import java.util.UUID

internal object ConfigurationProbeClient {
    // One session owns the disposable process; workers INSIDE it run in parallel.
    private val serial = Mutex()
    private val ownership = Any()
    private var generation = 0L
    private var process: Pair<IBinder, Int>? = null

    fun cancelBeforeConnection() = synchronized(ownership) {
        generation++
        process?.let { (binder, pid) ->
            if (binder.isBinderAlive && pid > 0 && pid != android.os.Process.myPid()) {
                android.os.Process.killProcess(pid)
            }
        }
        process = null
    }

    suspend fun test(configuration: ProxyConfiguration): LatencyResult =
        testAll(listOf(configuration)).last().second

    fun testAll(
        configurations: List<ProxyConfiguration>,
        physicalNetworkHandle: Long? = null
    ): Flow<Pair<UUID, LatencyResult>> = channelFlow {
        serial.withLock {
            val distinct = configurations.distinctBy { it.id }
            val (active, native) = distinct.partition(ActiveAmneziaProbe::requiresActiveProbe)
            // Testing the active AWG connection must not hold up Xray results.
            val activeJob = launch {
                for (configuration in active) {
                    val result = try {
                        when (val raw = ActiveAmneziaProbe.testIfActive(configuration)) {
                            is LatencyResult.Success -> ProbeLatency.result(raw.ms)
                            else -> LatencyResult.Failed
                        }
                    } catch (cancelled: CancellationException) { throw cancelled }
                    catch (_: Exception) { LatencyResult.Failed }
                    send(configuration.id to result)
                }
            }
            val encoded = native.mapNotNull { configuration ->
                val payload = runCatching { Json.encodeToString(configuration) }.getOrNull()
                if (payload == null || payload.toByteArray().size > ProbeBatchLimits.MAX_CONFIG_BYTES) {
                    send(configuration.id to LatencyResult.Failed)
                    null
                } else configuration to payload
            }
            val batches = ProbeBatchLimits.partitions(encoded.map { it.second.toByteArray().size })
            for (indices in batches) {
                val entries = indices.map(encoded::get)
                val payload = entries.joinToString(",", "[", "]") { it.second }
                withContext(Dispatchers.IO) {
                    openProbeBatch(Application.get().cacheDir, payload).use { descriptor ->
                        withContext(Dispatchers.Main.immediate) {
                            runBatch(entries.map { it.first }, descriptor, physicalNetworkHandle) { index, raw ->
                                trySend(entries[index].first.id to ProbeLatency.result(raw))
                            }
                        }
                    }
                }
            }
            activeJob.join()
        }
    }.buffer(Channel.UNLIMITED)

    private suspend fun runBatch(
        configurations: List<ProxyConfiguration>,
        descriptor: android.os.ParcelFileDescriptor,
        physicalNetworkHandle: Long?,
        publish: (Int, Int) -> Unit
    ) {
        val context = Application.get()
        val finished = CompletableDeferred<Unit>()
        val received = BooleanArray(configurations.size)
        val best = IntArray(configurations.size) { Int.MAX_VALUE }
        var remote: Messenger? = null
        var acknowledged = false
        val ticket = synchronized(ownership) { generation }
        val replies = Messenger(Handler(Looper.getMainLooper()) { message ->
            if (!finished.isCompleted) when (message.what) {
                0 -> synchronized(ownership) {
                    val endpoint = remote
                    if (ticket != generation || endpoint == null) finished.complete(Unit)
                    else {
                        process = endpoint.binder to message.arg2
                        acknowledged = true
                        runCatching { endpoint.send(Message.obtain().apply {
                            what = 1
                            replyTo = message.replyTo
                            data = Bundle().apply {
                                putParcelable("configurations", descriptor)
                                physicalNetworkHandle?.let { putLong("physicalNetworkHandle", it) }
                            }
                        }) }.onFailure { finished.complete(Unit) }
                    }
                }
                1 -> {
                    val index = message.arg2
                    if (index in received.indices && (!received[index] ||
                            (message.arg1 > 0 && message.arg1 < best[index]))) {
                        received[index] = true
                        if (message.arg1 > 0) best[index] = message.arg1
                        publish(index, message.arg1)
                    }
                }
                3 -> finished.complete(Unit)
                4 -> finished.completeExceptionally(ProbeNetworkUnavailable())
            }
            true
        })
        val connection = object : ServiceConnection {
            override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
                if (finished.isCompleted) return
                if (binder == null) { finished.complete(Unit); return }
                runCatching {
                    remote = Messenger(binder)
                    remote!!.send(Message.obtain().apply { what = 0; replyTo = replies })
                }.onFailure { finished.complete(Unit) }
            }
            override fun onServiceDisconnected(name: ComponentName?) { finished.complete(Unit) }
            override fun onBindingDied(name: ComponentName?) { finished.complete(Unit) }
            override fun onNullBinding(name: ComponentName?) { finished.complete(Unit) }
        }
        var bound = false
        try {
            bound = context.bindService(Intent(context, ConfigurationProbeService::class.java), connection, Context.BIND_AUTO_CREATE)
            if (bound) {
                val awg = configurations.count { it.outboundProtocol == OutboundProtocol.AMNEZIA_WG }
                withTimeoutOrNull(ProbeBatchLimits.deadlineMillis(configurations.filter { it.outboundProtocol != OutboundProtocol.AMNEZIA_WG }.sumOf { c ->
                    c.fullProfile?.let { runCatching { FullProfileProbePlan.outbounds(it).size }.getOrDefault(1) } ?: 1
                }, awg)) { finished.await() }
            }
            for (index in received.indices) if (!received[index]) publish(index, -1)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (unavailable: ProbeNetworkUnavailable) {
            throw unavailable
        } catch (_: Exception) {
            for (index in received.indices) if (!received[index]) publish(index, -1)
        } finally {
            if (!finished.isCompleted && acknowledged) {
                runCatching { remote?.send(Message.obtain().apply { what = 2 }) }
            }
            finished.complete(Unit) // Late callbacks must never start abandoned work.
            synchronized(ownership) { if (ticket == generation) process = null }
            if (bound) runCatching { context.unbindService(connection) }
        }
    }
}
