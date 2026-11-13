package hev.htproxy

/**
 * Stable JNI surface expected by HEV's dynamically registered Android bridge.
 * Keep the package, class and method names unchanged.
 */
object TProxyService {
    val workerEvents = pw.idrug.connections.engine.xray.NativeWorkerEvents()
    init {
        System.loadLibrary("hev-socks5-tunnel")
    }

    @JvmStatic
    external fun TProxyStartService(configPath: String, fd: Int, generation: Long): Boolean

    @JvmStatic
    fun onNativeStopped(generation: Long, result: Int) {
        workerEvents.exited(generation, result)
    }

    @JvmStatic
    external fun TProxyStopService(): Boolean

    @JvmStatic
    external fun TProxyIsRunning(): Boolean

    @JvmStatic
    external fun TProxyGetStats(): LongArray?
}
