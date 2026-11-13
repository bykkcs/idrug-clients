package pw.idrug.connections.engine.data.network

internal object ProbeResponsePolicy {
    fun accepted(code: Int, body: String): Boolean = code == 204 && body.isEmpty()
}
