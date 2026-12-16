package pw.idrug.connections.connection

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.content.ContextCompat
import java.io.Closeable
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import pw.idrug.connections.vpn.allowsTunnelProbes
import pw.idrug.connections.vpn.IDrugVpnService
import pw.idrug.connections.vpn.logging.IDrugDiagnostics

/** One application-lifetime loop for scoped health evidence. */
internal class ConnectionHealthMonitor(
    private val context: Context,
    private val controller: ConnectionController
) : Closeable {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val wake = Channel<Unit>(Channel.CONFLATED)
    private class ManualCheck(val service: IDrugVpnService, val token: Long, val path: Long)
    private val manualCheck = AtomicReference<ManualCheck?>()
    private val lastManualCheck = AtomicLong(Long.MIN_VALUE)
    private val power = context.getSystemService(PowerManager::class.java)
    private var job: Job? = null
    private val probe = AwakeHealthProbe { power.allowsTunnelProbes() }
    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != TUNNEL_CHANGED) {
                if (IDrugVpnService.liveInstance == null) return
                if (intent?.action == Intent.ACTION_SCREEN_OFF || !power.allowsTunnelProbes()) probe.pause()
            }
            wake.trySend(Unit)
        }
    }

    fun requestHealthCheck() {
        val service = IDrugVpnService.liveInstance ?: return
        val token = service.failoverToken() ?: return
        val path = service.healthPathGeneration() ?: return
        val at = now()
        val previous = lastManualCheck.get()
        if (previous != Long.MIN_VALUE && at - previous < 5_000L) return
        if (!lastManualCheck.compareAndSet(previous, at)) return
        manualCheck.set(ManualCheck(service, token, path))
        wake.trySend(Unit)
    }

    fun start() {
        if (job != null) return
        val filter = IntentFilter(TUNNEL_CHANGED).apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                addAction(PowerManager.ACTION_DEVICE_LIGHT_IDLE_MODE_CHANGED)
            }
        }
        ContextCompat.registerReceiver(context, receiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
        job = scope.launch {
            var identity: Long? = null
            var monitoredService: IDrugVpnService? = null
            var monitoredToken: Long? = null
            val schedule = HealthProbeSchedule()
            while (isActive) {
                val manual = manualCheck.getAndSet(null)
                val service = IDrugVpnService.liveInstance
                val token = service?.failoverToken()
                val revision = controller.commandRevision()
                val path = if (token != null) service.healthPathGeneration() else null
                val ownerChanged = identity != revision || monitoredService !== service || monitoredToken != token
                if (schedule.observe(now(), path, ownerChanged)) {
                    monitoredService = service
                    monitoredToken = token
                    identity = revision
                    ConnectionHealth.invalidate(System.currentTimeMillis())
                    if (service != null && token != null) {
                        if (path == null) {
                            publishHealth(service, token, HealthState.UNKNOWN, HealthEvidence.UNAVAILABLE,
                                HealthIssue.NO_NETWORK, System.currentTimeMillis())
                        } else service.refreshHealthNotification(token, ConnectionHealth.state.value)
                    }
                }
                // No polling when asleep, disconnected, or between two physical paths.
                if (service == null || token == null || path == null || !power.allowsTunnelProbes()) {
                    wake.receive()
                    continue
                }
                val isManual = manual != null && manual.service === service &&
                    manual.token == token && manual.path == path
                val wait = schedule.delayMillis(now(), isManual)
                if (wait > 0) {
                    withTimeoutOrNull(wait) { wake.receive() }
                    continue
                }
                try {
                    val wasHealthy = ConnectionHealth.state.value.status == HealthState.HEALTHY
                    if (schedule.canSkip(now(), isManual, wasHealthy) { service.getStats().first }) continue
                    // Preserve the full physical-route/owner check for active network I/O.
                    val network = service.failoverNetworkGeneration()
                    if (network == null || network.second != path) {
                        schedule.reset(now())
                        publishHealth(service, token, HealthState.UNKNOWN, HealthEvidence.UNAVAILABLE,
                            HealthIssue.NO_NETWORK, System.currentTimeMillis(), path)
                        wake.receive()
                        continue
                    }
                    if (ConnectionHealth.state.value.checkedAtMillis == null) {
                        publishHealth(service, token, HealthState.CHECKING, HealthEvidence.UNAVAILABLE,
                            HealthIssue.NONE, System.currentTimeMillis(), path)
                    }
                    val proof = probe.run { service.probeConnectionHealth(token) } ?: continue
                    val healthy = proof.healthy
                    if (!current(service, token, revision) || !power.allowsTunnelProbes()) continue
                    if (service.healthPathGeneration() != path || service.failoverNetworkGeneration() != network) {
                        ConnectionHealth.invalidate(System.currentTimeMillis())
                        service.refreshHealthNotification(token, ConnectionHealth.state.value)
                        schedule.reset(now())
                        continue
                    }
                    publishHealth(service, token, when (healthy) {
                        true -> HealthState.HEALTHY; false -> HealthState.DEGRADED; null -> HealthState.UNKNOWN
                    }, proof.evidence, when (healthy) {
                        false -> HealthIssue.PROBE_FAILED
                        null -> HealthIssue.PATH_UNVERIFIED
                        true -> if (proof.path == null) HealthIssue.PATH_UNVERIFIED else HealthIssue.NONE
                    }, System.currentTimeMillis(), network.second)
                    schedule.record(now(), healthy, if (healthy == true) service.getStats().first else -1L)
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (_: Exception) {
                    schedule.record(now(), null)
                    if (current(service, token, revision)) {
                        publishHealth(service, token, HealthState.UNKNOWN, HealthEvidence.UNAVAILABLE,
                            HealthIssue.LOCAL_ERROR, System.currentTimeMillis(), path)
                    }
                    IDrugDiagnostics.warn("connection health check deferred after local error")
                }
            }
        }
    }

    private fun publishHealth(service: IDrugVpnService, token: Long, status: HealthState,
        evidence: HealthEvidence, issue: HealthIssue, now: Long, pathGeneration: Long? = null) {
        val published = service.publishHealthIfCurrent(token, pathGeneration) {
            ConnectionHealth.publish(status, evidence, issue, now)
        }
        if (published) service.refreshHealthNotification(token, ConnectionHealth.state.value)
    }

    private fun current(service: IDrugVpnService, token: Long, revision: Long): Boolean =
        scope.isActive && IDrugVpnService.liveInstance === service &&
            controller.commandRevision() == revision && service.failoverToken() == token

    override fun close() {
        if (job != null) {
            context.unregisterReceiver(receiver)
        }
        scope.cancel()
        wake.close()
    }

    companion object {
        private const val TUNNEL_CHANGED = "pw.idrug.connections.action.REFRESH_TUNNEL_STATES"
        private fun now() = SystemClock.elapsedRealtime()
    }
}

/** Single caller. Cancelling a sleeping device's request must not stop the monitoring loop. */
internal class AwakeHealthProbe(private val awake: () -> Boolean) {
    private class Sleep : CancellationException()
    @Volatile private var running: Job? = null

    fun pause() {
        running?.cancel(Sleep())
    }

    suspend fun run(block: suspend () -> ConnectionHealthProbe): ConnectionHealthProbe? =
        supervisorScope {
            val check = async(start = CoroutineStart.LAZY) { block() }
            running = check
            try {
                // Register first so screen-off racing the initial check cannot miss this probe.
                if (!awake()) pause()
                check.await()
            } catch (_: Sleep) {
                ensureActive()
                null
            } finally {
                running = null
                if (!check.isCompleted) check.cancel()
            }
        }
}

/** Stable tunnel backs off exponentially (30s -> 60s -> 120s -> 240s interactive); failures still confirm in 3s. */
internal fun failoverProbeInterval(interactive: Boolean, healthyChecks: Int): Long =
    if (interactive) 30_000L * (1L shl healthyChecks.coerceIn(0, 3))
    else 180_000L * healthyChecks.coerceIn(1, 3)

/** One short confirmation per new incident, then battery-conscious backoff. */
internal fun healthProbeDelay(healthy: Boolean, failures: Int, confirmation: Long, normal: Long): Long =
    if (healthy) normal else if (failures == 1) confirmation else maxOf(60_000L, normal)
