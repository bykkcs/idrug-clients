package pw.idrug.connections.connection

internal object QuickTilePolicy {
    enum class Action { CONNECT, STOP, WAIT }

    fun selectProfile(last: String?, names: List<String>, usable: (String) -> Boolean): String? =
        (listOfNotNull(last) + names).distinct().firstOrNull(usable)
    fun isActive(state: ConnectionState): Boolean = state == ConnectionState.CONNECTED
    fun state(engine: ConnectionState, pending: ConnectionState?, failed: Boolean): ConnectionState = when {
        pending == ConnectionState.DISCONNECTING -> ConnectionState.DISCONNECTING
        engine == ConnectionState.CONNECTED || engine == ConnectionState.DISCONNECTING -> engine
        engine == ConnectionState.ERROR -> engine
        pending == ConnectionState.CONNECTING -> ConnectionState.CONNECTING
        failed && engine == ConnectionState.DISCONNECTED -> ConnectionState.ERROR
        else -> engine
    }
    fun action(state: ConnectionState): Action = when {
        state == ConnectionState.CONNECTED || state == ConnectionState.CONNECTING -> Action.STOP
        state == ConnectionState.DISCONNECTING -> Action.WAIT
        else -> Action.CONNECT
    }
}
