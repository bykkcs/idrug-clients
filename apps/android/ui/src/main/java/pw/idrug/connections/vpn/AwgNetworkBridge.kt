package pw.idrug.connections.vpn

import androidx.annotation.Keep

/** Loaded by AmneziaWgTunnel; callbacks remain installed until Device.Close finishes. */
@Keep
internal object AwgNetworkBridge {
    @Volatile private var protector: ((Int) -> Boolean)? = null
    fun install(protect: (Int) -> Boolean) {
        protector = protect
        check(initialize0()) { "AWG socket callback could not be installed" }
    }
    fun clear() { protector = null }
    @JvmStatic fun protectFd(fd: Int): Boolean = protector?.invoke(fd) ?: false
    fun refresh(handle: Int, endpoints: String) {
        check(refresh0(handle, endpoints) == 0) { "AWG network recovery failed" }
    }
    @JvmStatic private external fun initialize0(): Boolean
    @JvmStatic private external fun refresh0(handle: Int, endpoints: String): Int
}
