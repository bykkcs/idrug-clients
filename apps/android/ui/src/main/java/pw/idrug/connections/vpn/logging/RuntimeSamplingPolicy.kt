package pw.idrug.connections.vpn.logging

internal object RuntimeSamplingPolicy {
    fun intervalMillis(interactive: Boolean, vpnConnected: Boolean): Long = when {
        !vpnConnected -> 30_000L
        !interactive -> 10_000L
        else -> 2_000L
    }
}
