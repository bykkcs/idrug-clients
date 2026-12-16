package pw.idrug.connections.vpn

import android.os.Build
import android.os.PowerManager

internal fun PowerManager?.inLightIdle(): Boolean =
    Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU && this?.isDeviceLightIdleMode == true

internal fun PowerManager?.allowsTunnelProbes(): Boolean =
    this == null || (isInteractive && !isDeviceIdleMode && !inLightIdle())

/** Pause immediately on entry. Only the last restriction leaving calls for path refresh. */
internal class DeviceIdleTransition(
    initiallyIdle: Boolean,
    initiallyLightIdle: Boolean = false,
    private val pauseProbes: () -> Unit = {}
) {
    private var idle = initiallyIdle || initiallyLightIdle

    fun update(isIdle: Boolean, isLightIdle: Boolean = false): Boolean {
        val restricted = isIdle || isLightIdle
        if (restricted == idle) return false
        idle = restricted
        if (restricted) pauseProbes()
        return !restricted
    }
}
