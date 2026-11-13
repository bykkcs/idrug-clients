package pw.idrug.connections.engine.mihomo

import android.content.Context
import android.os.SystemClock
import java.io.File
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.Executors
import pw.idrug.connections.engine.SocketProtector
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.vpn.ProxyCoreChoice
import pw.idrug.connections.engine.vpn.ProxyTunnelCore
import pw.idrug.connections.engine.xray.LocalProxyCredentials
import pw.idrug.connections.engine.xray.StopCompletionQueue
import pw.idrug.connections.engine.xray.XrayConfigurationOptions
import pw.idrug.connections.engine.xray.XrayRuntimeTransition
import pw.idrug.connections.vpn.logging.IDrugDiagnostics

internal class MihomoTunnelCore(context: Context) : ProxyTunnelCore {
    override val choice = ProxyCoreChoice.MIHOMO
    override val localCredentials = LocalProxyCredentials.create()
    private val home = File(context.noBackupFilesDir, "mihomo").absolutePath
    private val executor = Executors.newSingleThreadExecutor { r -> Thread(r, "idrug-mihomo-core").apply { isDaemon = true } }
    private val callbacks = StopCompletionQueue()
    private val resources = pw.idrug.connections.engine.data.network.FullProfileResources(
        File(context.noBackupFilesDir, "full-profile-resources"))
    private val compiler = MihomoConfigurationBuilder(resources::read)
    private val transition = XrayRuntimeTransition()
    @Volatile override var isReady = false
        private set
    private var port = 0
    private var healthPort = 0
    private var runtime: String? = null
    private var runtimeResources: AutoCloseable? = null
    private var initialDown = 0L
    private var initialUp = 0L

    override fun start(configuration: ProxyConfiguration, options: XrayConfigurationOptions,
        routingDescriptor: String?, onStarted: () -> Unit, onFailure: (Throwable) -> Unit) {
        executor.execute {
            var pendingResources: AutoCloseable? = null
            try {
                pendingResources = resources.pin(configuration.fullProfile?.resourcesId)
                port = reservePort(); healthPort = generateSequence(::reservePort).first { it != port }
                val raw = compiler.build(configuration, options, port, healthPort, routingDescriptor, localCredentials)
                MihomoNative.start(raw, home)
                awaitListener(port); awaitListener(healthPort)
                initialDown = MihomoNative.downloaded(); initialUp = MihomoNative.uploaded()
                runtime = raw; isReady = true
                runtimeResources = pendingResources
                pendingResources = null
                IDrugDiagnostics.mark("mihomo core ready version=${MihomoNative.version()} datapath=local-socks")
                onStarted()
            } catch (error: Throwable) {
                isReady = false; runCatching { MihomoNative.stop() }
                runtimeResources?.close(); runtimeResources = null
                IDrugDiagnostics.error("mihomo start failed", error); onFailure(error)
            } finally { pendingResources?.close() }
        }
    }

    override fun reconfigure(configuration: ProxyConfiguration, options: XrayConfigurationOptions,
        routingDescriptor: String?, quiescePackets: () -> Unit, resumePackets: () -> Unit,
        onComplete: () -> Unit, onFailure: (Throwable) -> Unit) {
        if (!isReady || callbacks.isStopping()) return onFailure(IllegalStateException("Mihomo is stopping"))
        executor.execute {
            var pendingResources: AutoCloseable? = null
            try {
                check(isReady && !callbacks.isStopping())
                pendingResources = resources.pin(configuration.fullProfile?.resourcesId)
                val old = checkNotNull(runtime)
                val next = compiler.build(configuration, options, port, healthPort, routingDescriptor, localCredentials)
                if (old == next) return@execute onComplete()
                MihomoNative.validate(next) // Refuse incompatible settings before lending packet ownership.
                transition.replace(quiesce = quiescePackets,
                    activate = { isReady = false; MihomoNative.stop(); MihomoNative.start(next, home); awaitListener(port); awaitListener(healthPort); isReady = true },
                    restore = { isReady = false; MihomoNative.stop(); MihomoNative.start(old, home); awaitListener(port); awaitListener(healthPort); isReady = true },
                    resume = resumePackets)
                runtimeResources?.close()
                runtimeResources = pendingResources
                pendingResources = null
                runtime = next
                IDrugDiagnostics.mark("mihomo reconfigured generation=${transition.generation}")
                onComplete()
            } catch (error: Throwable) {
                if (transition.phase == XrayRuntimeTransition.Phase.FAILED) isReady = false
                IDrugDiagnostics.error("mihomo reconfigure failed", error); onFailure(error)
            } finally { pendingResources?.close() }
        }
    }
    override fun recoverNetwork(prepareNetwork: () -> Unit, onComplete: () -> Unit, onFailure: (Throwable) -> Unit) {
        executor.execute {
            try {
                check(!callbacks.isStopping()) { "Mihomo is stopping" }
                checkNotNull(runtime) { "Mihomo runtime is unavailable" }
                isReady = false
                MihomoNative.pauseNetwork()
                prepareNetwork()
                // Native pause cancelled/drained physical sockets before the
                // Android selection changed. Keep listeners, providers and DNS maps.
                MihomoNative.resumeNetwork()
                awaitListener(port); awaitListener(healthPort)
                isReady = true
                onComplete()
            } catch (error: Throwable) {
                isReady = false
                onFailure(error)
            }
        }
    }

    override fun physicalNetworkAvailable(available: Boolean) { MihomoNative.physicalNetwork(available) }

    override fun stop(onComplete: Runnable) {
        when (callbacks.register(onComplete)) {
            StopCompletionQueue.Registration.ALREADY_STOPPED -> return onComplete.run()
            StopCompletionQueue.Registration.QUEUED -> return
            StopCompletionQueue.Registration.START_STOP -> Unit
        }
        executor.execute {
            try { isReady = false; MihomoNative.stop() }
            catch (error: Throwable) { IDrugDiagnostics.error("mihomo stop failed", error) }
            finally {
                runtime = null; port = 0; healthPort = 0
                runtimeResources?.close(); runtimeResources = null
                val pending = callbacks.complete(); executor.shutdown()
                pending.forEach { runCatching(it::run) }
            }
        }
    }
    override fun localProxyPort(): Int { check(isReady); return port }
    override fun healthProxyPort(): Int { check(isReady); return healthPort }
    override fun traffic(): Pair<Long,Long> = (MihomoNative.downloaded() - initialDown).coerceAtLeast(0) to
        (MihomoNative.uploaded() - initialUp).coerceAtLeast(0)
    private fun reservePort() = ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }
    private fun awaitListener(p: Int) {
        val deadline = SystemClock.elapsedRealtime() + 5_000
        while (SystemClock.elapsedRealtime() < deadline) {
            if (runCatching { Socket().use { socket ->
                socket.connect(InetSocketAddress("127.0.0.1",p), 100)
                socket.soTimeout = 250
                val input = socket.getInputStream()
                val output = socket.getOutputStream()
                output.write(byteArrayOf(5, 1, 2)); output.flush()
                check(input.read() == 5 && input.read() == 2)
                val user = localCredentials.username.toByteArray(Charsets.UTF_8)
                val password = localCredentials.password.toByteArray(Charsets.UTF_8)
                output.write(byteArrayOf(1, user.size.toByte())); output.write(user)
                output.write(password.size); output.write(password); output.flush()
                check(input.read() == 1 && input.read() == 0)
            } }.isSuccess) return
            Thread.sleep(20)
        }
        error("Mihomo local proxy did not start")
    }
}
