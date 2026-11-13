package pw.idrug.connections.connection

import pw.idrug.connections.vpn.IDrugVpnService

internal enum class ConnectionStartWaitDecision { WAIT, RUNNING, WAITING_NETWORK, FAILED }

/** The service can accept a command without having a usable radio yet. */
internal fun connectionStartWaitDecision(
    currentCommand: Boolean,
    rejected: Boolean,
    acceptedPreviously: Boolean,
    expectedNonce: Long,
    observedNonce: Long?,
    acknowledgedRunning: Boolean,
    deferredForNetwork: Boolean,
    lifecycle: IDrugVpnService.LifecycleState?,
    deadlineReached: Boolean
): ConnectionStartWaitDecision = when {
    !currentCommand || rejected -> ConnectionStartWaitDecision.FAILED
    acceptedPreviously && observedNonce != expectedNonce -> ConnectionStartWaitDecision.FAILED
    observedNonce == expectedNonce && acknowledgedRunning -> ConnectionStartWaitDecision.RUNNING
    observedNonce == expectedNonce && deferredForNetwork &&
        lifecycle == IDrugVpnService.LifecycleState.CONNECTING -> ConnectionStartWaitDecision.WAITING_NETWORK
    lifecycle == IDrugVpnService.LifecycleState.ERROR -> ConnectionStartWaitDecision.FAILED
    acceptedPreviously && lifecycle == IDrugVpnService.LifecycleState.IDLE -> ConnectionStartWaitDecision.FAILED
    deadlineReached -> ConnectionStartWaitDecision.FAILED
    else -> ConnectionStartWaitDecision.WAIT
}
