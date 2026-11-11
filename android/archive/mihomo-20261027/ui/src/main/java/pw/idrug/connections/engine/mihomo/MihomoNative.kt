package pw.idrug.connections.engine.mihomo

import androidx.annotation.Keep
import pw.idrug.connections.engine.SocketProtector

/** Dedicated JNI namespace: does not collide with libXray's go.Seq/libgojni. */
@Keep
internal object MihomoNative {
    private val loaded by lazy { System.loadLibrary("idrugmihomo") }
    @JvmStatic fun protectFd(fd: Int): Boolean = SocketProtector.protectXray(fd)
    @JvmStatic fun emitNativeLog(message: String) {
        if (pw.idrug.connections.vpn.logging.IDrugDiagnostics.isEnabled())
            pw.idrug.connections.vpn.logging.IDrugDiagnostics.mark("mihomo " +
                pw.idrug.connections.diagnostics.DiagnosticExporter.redactMessage(message.trim()))
    }
    fun start(raw: String, home: String) { loaded; start0(raw,home)?.let { error(it) } }
    fun stop() { loaded; stop0()?.let { error(it) } }
    fun pauseNetwork() { loaded; pauseNetwork0()?.let { error(it) } }
    fun resumeNetwork() { loaded; resumeNetwork0()?.let { error(it) } }
    fun validate(raw: String) { loaded; validate0(raw)?.let { error(it) } }
    fun downloaded(): Long { loaded; return downloaded0() }
    fun uploaded(): Long { loaded; return uploaded0() }
    fun probe(proxy: String, roots: String): Long { loaded; return probe0(proxy,roots) }
    fun physicalNetwork(available: Boolean) { loaded; physicalNetwork0(available) }
    private external fun physicalNetwork0(available: Boolean)
    fun version() = pw.idrug.connections.BuildConfig.MIHOMO_CORE_VERSION
    private external fun start0(raw: String, home: String): String?
    private external fun stop0(): String?
    private external fun pauseNetwork0(): String?
    private external fun resumeNetwork0(): String?
    private external fun validate0(raw: String): String?
    private external fun downloaded0(): Long
    private external fun uploaded0(): Long
    private external fun probe0(proxy: String, roots: String): Long
}
