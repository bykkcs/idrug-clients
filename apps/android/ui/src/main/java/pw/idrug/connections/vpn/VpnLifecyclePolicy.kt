package pw.idrug.connections.vpn

/** Pure request-ownership policy shared by VPN lifecycle finalizers. */
internal object VpnLifecyclePolicy {
    data class StopFinalization(
        val ownsLatestRequest: Boolean,
        val stopService: Boolean
    )

    data class CleanupDisposition(
        val restartConnection: Boolean,
        val publishIdle: Boolean,
        val removeForeground: Boolean,
        val clearDiagnosticError: Boolean
    )

    fun stopFinalization(
        completedRequest: Long,
        latestRequest: Long,
        stopServiceRequested: Boolean
    ): StopFinalization {
        val ownsLatestRequest = completedRequest == latestRequest
        return StopFinalization(
            ownsLatestRequest = ownsLatestRequest,
            stopService = ownsLatestRequest && stopServiceRequested
        )
    }

    fun isConnectionAcknowledged(
        isRunning: Boolean,
        expectedNonce: Long,
        acknowledgedNonce: Long?
    ): Boolean = isRunning && expectedNonce > 0L && acknowledgedNonce == expectedNonce

    fun isValidConnectionNonce(nonce: Long): Boolean = nonce > 0L

    /**
     * A switch fallback is a single connection generation from the observer's
     * perspective. Terminal cleanup always publishes IDLE and releases the
     * foreground lease; a diagnostic error may survive that final state long
     * enough for the controller to snapshot it.
     */
    fun cleanupDisposition(
        restartAfterCleanup: Boolean,
        preserveDiagnosticError: Boolean
    ): CleanupDisposition = if (restartAfterCleanup) {
        CleanupDisposition(
            restartConnection = true,
            publishIdle = false,
            removeForeground = false,
            clearDiagnosticError = true
        )
    } else {
        CleanupDisposition(
            restartConnection = false,
            publishIdle = true,
            removeForeground = true,
            clearDiagnosticError = !preserveDiagnosticError
        )
    }

    /** A TUN-preserving switch is valid only for an explicit switch command. */
    fun shouldSwitchGeneration(
        explicitSwitch: Boolean,
        routingUnchanged: Boolean,
        serviceOwnsVpn: Boolean
    ): Boolean = explicitSwitch && routingUnchanged && serviceOwnsVpn
}
