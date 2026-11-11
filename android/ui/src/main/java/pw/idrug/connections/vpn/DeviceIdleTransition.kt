package pw.idrug.connections.vpn

/** Receiver-thread state: duplicate broadcasts and ordinary screen toggles do no work. */
internal class DeviceIdleTransition(initiallyIdle: Boolean, initiallyLightIdle: Boolean = false) {
    private var idle = initiallyIdle || initiallyLightIdle

    fun update(isIdle: Boolean, isLightIdle: Boolean = false): Boolean {
        val restricted = isIdle || isLightIdle
        val leftIdle = idle && !restricted
        idle = restricted
        return leftIdle
    }
}
