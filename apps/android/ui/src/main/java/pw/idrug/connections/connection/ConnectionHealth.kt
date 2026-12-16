package pw.idrug.connections.connection

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

enum class HealthState { UNKNOWN, CHECKING, HEALTHY, DEGRADED }
enum class HealthEvidence { CORE_PROXY, VPN_PATH, UNAVAILABLE, BYPASSED }
enum class HealthIssue { NONE, PROBE_FAILED, NO_NETWORK, PATH_UNVERIFIED, LOCAL_ERROR }
data class ConnectionHealthEvent(val atMillis: Long, val status: HealthState, val evidence: HealthEvidence, val issue: HealthIssue)
data class ConnectionHealthSnapshot(
    val status: HealthState = HealthState.UNKNOWN,
    val evidence: HealthEvidence = HealthEvidence.UNAVAILABLE,
    val issue: HealthIssue = HealthIssue.NONE,
    val checkedAtMillis: Long? = null,
    val lastHealthyAtMillis: Long? = null,
    val history: List<ConnectionHealthEvent> = emptyList()
)

/** Application-lifetime cache. Contains only bounded diagnostic enums, never profile/user data. */
object ConnectionHealth {
    private val mutableState = MutableStateFlow(ConnectionHealthSnapshot())
    val state: StateFlow<ConnectionHealthSnapshot> = mutableState.asStateFlow()
    internal fun invalidate(now: Long) {
        mutableState.value = invalidateConnectionHealth(mutableState.value, now)
    }
    internal fun publish(status: HealthState, evidence: HealthEvidence, issue: HealthIssue, now: Long) {
        mutableState.value = reduceConnectionHealth(mutableState.value, status, evidence, issue, now)
    }
}

internal fun reduceConnectionHealth(old: ConnectionHealthSnapshot, status: HealthState,
    evidence: HealthEvidence, issue: HealthIssue, now: Long): ConnectionHealthSnapshot {
    val changed = old.status != status || old.evidence != evidence || old.issue != issue
    val events = if (changed) (old.history + ConnectionHealthEvent(now, status, evidence, issue)).takeLast(5) else old.history
    return ConnectionHealthSnapshot(status, evidence, issue,
        if (status == HealthState.UNKNOWN && issue == HealthIssue.NONE) old.checkedAtMillis else now,
        if (status == HealthState.HEALTHY) now else old.lastHealthyAtMillis, events)
}

internal data class ConnectionHealthProbe(val core: Boolean?, val path: Boolean?, val bypassed: Boolean = false) {
    val evidence get() = when { path != null -> HealthEvidence.VPN_PATH; core != null -> HealthEvidence.CORE_PROXY
        bypassed -> HealthEvidence.BYPASSED; else -> HealthEvidence.UNAVAILABLE }
    val healthy get() = if (core == false || path == false) false else path ?: core
}

/** Historical proof stays in timestamps/history; a new owner/path has no current proof. */
internal fun invalidateConnectionHealth(old: ConnectionHealthSnapshot, now: Long): ConnectionHealthSnapshot =
    reduceConnectionHealth(old, HealthState.UNKNOWN, HealthEvidence.UNAVAILABLE, HealthIssue.NONE, now)
