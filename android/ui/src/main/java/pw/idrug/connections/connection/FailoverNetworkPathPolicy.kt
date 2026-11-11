package pw.idrug.connections.connection

/** A held VPN has no selected socket path after core cleanup; the physical path can still be probed. */
internal object FailoverNetworkPathPolicy {
    fun canProbe(physicalHandle: Long, selectedHandle: Long?, holdingForRecovery: Boolean): Boolean =
        selectedHandle == physicalHandle || (holdingForRecovery && selectedHandle == null)
}
