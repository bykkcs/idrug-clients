package pw.idrug.connections.connection

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.content.ContextCompat
import java.io.Closeable
import java.util.concurrent.atomic.AtomicLong
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.collect
import pw.idrug.connections.engine.data.network.LatencyResult
import pw.idrug.connections.engine.data.network.LatencyTester
import pw.idrug.connections.storage.IDrugPreferences
import pw.idrug.connections.vpn.IDrugVpnService
import pw.idrug.connections.play.PlayTunnelPolicy
import pw.idrug.connections.vpn.logging.IDrugDiagnostics

/** Application lifetime, but no timer, requests or wake locks while VPN/setting is off. */
internal class AutoFailoverCoordinator(
    private val context: Context,
    private val repository: ConnectionRepository,
    private val controller: ConnectionController
) : Closeable {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val wake = Channel<Unit>(Channel.CONFLATED)
    private val prefs = context.getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
    private val preferencesRevision = AtomicLong()
    private val policy = AutoFailoverPolicy()
    private var job: Job? = null
    private var healthyChecks = 0
    private val preferenceListener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == AutoFailoverSettings.ENABLED || key == AutoFailoverSettings.RESERVES) {
            preferencesRevision.incrementAndGet()
            IDrugVpnService.liveInstance?.refreshAutomaticRecoverySettings()
            wake.trySend(Unit)
        }
    }
    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) { wake.trySend(Unit) }
    }

    fun start() {
        if (job != null) return
        prefs.registerOnSharedPreferenceChangeListener(preferenceListener)
        ContextCompat.registerReceiver(context, receiver,
            IntentFilter("pw.idrug.connections.action.REFRESH_TUNNEL_STATES"), ContextCompat.RECEIVER_NOT_EXPORTED)
        job = scope.launch {
            var identity: Pair<Long, Long>? = null
            var due = 0L
            while (isActive) {
                val nextIdentity = controller.commandRevision() to preferencesRevision.get()
                if (identity != nextIdentity) {
                    identity = nextIdentity
                    policy.reset()
                    healthyChecks = 0
                    due = now() + SETTLE_MILLIS
                }
                val service = IDrugVpnService.liveInstance
                val token = service?.failoverToken()
                val reserves = AutoFailoverSettings.reserves(prefs)
                if (!prefs.getBoolean(AutoFailoverSettings.ENABLED, false) || reserves.isEmpty() ||
                    service == null || token == null) {
                    policy.reset()
                    due = now() + SETTLE_MILLIS
                    wake.receive()
                    continue
                }
                if (now() < due) {
                    withTimeoutOrNull((due - now()).coerceAtLeast(1)) { wake.receive() }
                    continue
                }
                try {
                    val revision = nextIdentity
                    val network = service.failoverNetworkGeneration()
                    if (network == null) {
                        policy.observeNetwork(null)
                        due = now() + SETTLE_MILLIS
                        // The service publishes both loss and recovery edges.
                        // Airplane mode/elevator must not poll ConnectivityManager
                        // every 12 seconds indefinitely while the radio is absent.
                        if (service.recoverySnapshot().stage == ConnectionRecoveryStage.WAITING_NETWORK) {
                            wake.receive()
                        }
                        continue
                    }
                    if (policy.observeNetwork(network)) {
                        healthyChecks = 0
                        due = now() + SETTLE_MILLIS
                        continue
                    }
                    val healthy = service.probeActiveTraffic(token)
                    if (!current(service, token, revision)) {
                        due = now() + SETTLE_MILLIS
                        continue
                    }
                    val checkedNetwork = service.failoverNetworkGeneration()
                    if (checkedNetwork != network) {
                        policy.observeNetwork(checkedNetwork)
                        due = now() + SETTLE_MILLIS
                        continue
                    }
                    if (healthy == null) {
                        // No safe probe route (e.g. a LAN-only AWG configuration) is not a dead server.
                        policy.inconclusive()
                        due = now() + IDLE_INTERVAL_MILLIS
                        continue
                    }
                    healthyChecks = if (healthy) (healthyChecks + 1).coerceAtMost(3) else 0
                    policy.beginRetry(now())
                    if (healthy && (service.automaticFailoverChecking || service.failoverHolding)) {
                        controller.confirmAutomaticConnection(revision.first, service, token)
                    }
                    // Native selection repairs individual members first. Only
                    // sustained failure of the whole profile may escalate to
                    // explicitly selected external reserves (including AWG).
                    val nativeGroup = service.nativeAutomaticSelection &&
                        !service.automaticFailoverChecking && !service.failoverHolding
                    val grace = if (nativeGroup) NATIVE_GROUP_RECOVERY_MILLIS else 0L
                    if (policy.sample(healthy, now(), minimumFailureMillis = grace)) {
                        recover(service, token, revision, reserves, network)
                    }
                    val confirmation = if (nativeGroup) NATIVE_GROUP_RECOVERY_MILLIS else CONFIRM_MILLIS
                    due = now() + policy.waitMillis(now(), if (!healthy) confirmation else interval())
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    policy.inconclusive()
                    due = now() + IDLE_INTERVAL_MILLIS
                    IDrugDiagnostics.warn("automatic failover deferred after local error")
                }
            }
        }
    }

    private suspend fun recover(
        service: IDrugVpnService,
        initialToken: Long,
        revision: Pair<Long, Long>,
        reserves: List<String>,
        incidentNetwork: Pair<Long, Long>
    ) {
        if (!current(service, initialToken, revision) ||
            service.failoverNetworkGeneration() != incidentNetwork) {
            policy.inconclusive()
            return
        }
        val names = repository.profileNames()
        val activeId = service.activeConfigurationId?.toString()
        val candidates = reserves.filterNot { it == activeId }.mapNotNull { id ->
            names.firstNotNullOfOrNull { name ->
                if (repository.profileStore.isConnectionBlocked(name)) return@firstNotNullOfOrNull null
                repository.profiles(name).firstOrNull { it.id.toString() == id }?.let { name to it }
            }
        }.filter { (_, configuration) ->
            PlayTunnelPolicy.accepts(configuration) &&
                (configuration.outboundProtocol != pw.idrug.connections.engine.data.model.OutboundProtocol.AMNEZIA_WG ||
                    runCatching {
                        pw.idrug.connections.engine.data.model.AmneziaWgConfigSupport.hasInternetRoute(
                            requireNotNull(configuration.amneziaWgConfig))
                    }.getOrDefault(false))
        }
        // The disposable configuration tester is started only after the active
        // tunnel has failed two checks. A failed test is inconclusive, not proof
        // that the physical network or every server is down.
        IDrugDiagnostics.mark("automatic failover reserve verification started count=${candidates.size}")
        val verified = probeReserves(service, initialToken, revision, incidentNetwork,
            candidates.map { it.second }) ?: run {
            policy.inconclusive()
            return
        }
        val verifiedCandidates = candidates.filter { it.second.id.toString() in verified }
        if (verifiedCandidates.isEmpty()) {
            policy.deferUnverified(now())
            IDrugDiagnostics.warn("automatic failover found no verified reserve; waiting")
            return
        }
        val verifiedIds = verifiedCandidates.map { it.second.id.toString() }
        IDrugDiagnostics.mark("automatic failover reserve verification passed count=${verifiedIds.size}")
        var expectedNetwork = incidentNetwork
        var token = initialToken
        var switched = false
        // Snapshot only identifiers here; read the config again before each attempt, so deletion wins.
        while (current(service, token, revision)) {
            if (service.failoverNetworkGeneration() != expectedNetwork) {
                policy.inconclusive()
                return
            }
            val id = policy.next(service.activeConfigurationId?.toString(), verifiedIds, now()) ?: break
            val probed = verifiedCandidates.first { it.second.id.toString() == id }
            if (repository.profileStore.isConnectionBlocked(probed.first)) continue
            val entry = repository.profiles(probed.first)
                .firstOrNull { it.id.toString() == id && it.contentEquals(probed.second) }
                ?.let { probed.first to it } ?: continue
            if (!PlayTunnelPolicy.accepts(entry.second)) continue
            // Reject a LAN-only reserve BEFORE replacing the Internet VPN's route ownership.
            if (entry.second.outboundProtocol == pw.idrug.connections.engine.data.model.OutboundProtocol.AMNEZIA_WG &&
                !runCatching {
                    pw.idrug.connections.engine.data.model.AmneziaWgConfigSupport.hasInternetRoute(
                        requireNotNull(entry.second.amneziaWgConfig))
                }.getOrDefault(false)) continue
            // Failover must not depend on downloading rules through the broken connection.
            // Reuse/upgrade local rules, or the same bundled fallback as a normal first connection.
            repository.prepareSmartRouting(allowNetwork = false)
            if (!current(service, token, revision)) return
            // An isolated AWG test must not keep the same peer key alive while it becomes active.
            pw.idrug.connections.engine.data.network.ConfigurationProbeClient.cancelBeforeConnection()
            withContext(Dispatchers.Main.immediate) {
                pw.idrug.connections.Application.getLatencyTestCoordinator().cancelAll()
            }
            if (!current(service, token, revision)) return
            if (service.failoverNetworkGeneration() != expectedNetwork) {
                policy.inconclusive()
                return
            }
            // The service retains the active app routing and serializes this request with STOP.
            token = controller.switchAutomatically(revision.first, service, token, entry.first, entry.second)
                ?: return
            switched = true
            val started = withTimeoutOrNull(45_000) {
                while (current(service, token, revision) && service.failoverTransitioning()) delay(100)
                current(service, token, revision)
            } == true
            if (!started || !current(service, token, revision)) return
            delay(1_500)
            val network = service.failoverNetworkGeneration()
            if (network == null || network.first != incidentNetwork.first) {
                policy.inconclusive()
                return
            }
            expectedNetwork = network
            val healthy = service.probeActiveTraffic(token)
            if (!current(service, token, revision)) return
            if (service.failoverNetworkGeneration() != network || healthy == null) {
                policy.inconclusive()
                return
            }
            if (healthy == true) {
                if (!controller.confirmAutomaticConnection(revision.first, service, token, entry.first, entry.second)) return
                policy.sample(true, now())
                IDrugDiagnostics.mark("automatic failover verified by HTTPS")
                return
            }
        }
        if (current(service, token, revision)) {
            if (!switched) {
                policy.deferUnverified(now())
                IDrugDiagnostics.warn("automatic failover reserves changed before switching; waiting")
                return
            }
            policy.exhausted(now())
            service.reportFailoverExhausted(token)
            IDrugDiagnostics.warn("automatic failover exhausted reserves; backing off")
        }
    }

    private suspend fun probeReserves(
        service: IDrugVpnService,
        token: Long,
        revision: Pair<Long, Long>,
        network: Pair<Long, Long>,
        configurations: List<pw.idrug.connections.engine.data.model.ProxyConfiguration>
    ): Set<String>? = coroutineScope {
        if (configurations.isEmpty()) return@coroutineScope emptySet()
        val verified = linkedSetOf<String>()
        val probe = async {
            withTimeoutOrNull(RESERVE_PROBE_TIMEOUT_MILLIS) {
                LatencyTester.testAll(configurations, physicalNetworkHandle = network.first).collect { (id, result) ->
                    if (result is LatencyResult.Success) verified.add(id.toString())
                }
            }
        }
        while (!probe.isCompleted) {
            if (!current(service, token, revision) || service.failoverNetworkGeneration() != network) {
                probe.cancelAndJoin()
                return@coroutineScope null
            }
            delay(250)
        }
        probe.await()
        if (!current(service, token, revision) || service.failoverNetworkGeneration() != network) null
        else verified
    }

    private fun current(service: IDrugVpnService, token: Long, revision: Pair<Long, Long>): Boolean =
        scope.isActive && FailoverCommandGuard.accepts(
            enabled = prefs.getBoolean(AutoFailoverSettings.ENABLED, false),
            sameService = IDrugVpnService.liveInstance === service,
            expectedController = revision.first, controller = controller.commandRevision(),
            expectedPreferences = revision.second, preferences = preferencesRevision.get(),
            expectedRequest = token, request = service.failoverToken()
        )

    private fun interval(): Long = failoverProbeInterval(
        context.getSystemService(PowerManager::class.java)?.isInteractive == true, healthyChecks
    )

    override fun close() {
        if (job != null) {
            context.unregisterReceiver(receiver)
            prefs.unregisterOnSharedPreferenceChangeListener(preferenceListener)
        }
        scope.cancel()
        wake.close()
    }

    companion object {
        private fun now() = SystemClock.elapsedRealtime()
        private const val SETTLE_MILLIS = 12_000L
        private const val CONFIRM_MILLIS = 3_000L
        private const val NATIVE_GROUP_RECOVERY_MILLIS = 45_000L
        private const val IDLE_INTERVAL_MILLIS = 60_000L
        private const val RESERVE_PROBE_TIMEOUT_MILLIS = 45_000L
    }
}

/** Stable idle tunnel backs off, but failures still get the existing 3-second confirmation. */
internal fun failoverProbeInterval(interactive: Boolean, healthyChecks: Int): Long =
    if (interactive) 20_000L else 60_000L * healthyChecks.coerceIn(1, 3)
