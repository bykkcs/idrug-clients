package pw.idrug.connections.vpn

import android.content.Context
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import org.amnezia.awg.GoBackend
import org.amnezia.awg.util.SharedLibraryLoader
import java.util.concurrent.Executors

/** Small lifecycle wrapper around the official amneziawg-go Android API. */
internal class AmneziaWgTunnel(context: Context) {
    @Volatile
    private var handle: Int = -1
    @Volatile private var cachedTrafficAtMillis: Long = 0L
    @Volatile private var cachedTraffic: Pair<Long, Long> = 0L to 0L
    private val networkExecutor = Executors.newSingleThreadExecutor { task ->
        Thread(task, "idrug-awg-network").apply { isDaemon = true }
    }
    var endpointUpdates: (() -> String)? = null

    init {
        SharedLibraryLoader.loadSharedLibrary(context.applicationContext, "wg-go")
    }

    val isReady: Boolean
        get() = handle >= 0

    fun start(
        interfaceName: String,
        detachedTunFd: Int,
        userspaceConfig: String,
        protectSocket: (Int) -> Boolean
    ) {
        check(handle < 0) { "AmneziaWG tunnel is already running" }
        try {
            AwgNetworkBridge.install(protectSocket)
        } catch (failure: Throwable) {
            // No native call has consumed the descriptor yet.
            ParcelFileDescriptor.adoptFd(detachedTunFd).close()
            throw failure
        }
        val startedHandle = GoBackend.awgTurnOn(interfaceName, detachedTunFd, userspaceConfig)
        if (startedHandle < 0) {
            // awgTurnOn consumes the detached FD on success and failure.
            AwgNetworkBridge.clear()
            error("AmneziaWG activation failed with code $startedHandle")
        }
        handle = startedHandle
        val sockets = listOf(
            GoBackend.awgGetSocketV4(startedHandle),
            GoBackend.awgGetSocketV6(startedHandle)
        ).filter { it >= 0 }
        if (sockets.any { !protectSocket(it) }) {
            stop()
            error("Android could not protect the AmneziaWG transport socket")
        }
    }

    fun stop() {
        val active = handle
        handle = -1
        cachedTrafficAtMillis = 0L
        cachedTraffic = 0L to 0L
        if (active >= 0) GoBackend.awgTurnOff(active)
        AwgNetworkBridge.clear()
        networkExecutor.shutdown()
    }

    fun recoverNetwork(prepareNetwork: () -> Unit, onComplete: () -> Unit, onFailure: (Throwable) -> Unit) {
        networkExecutor.execute {
            try {
                val active = handle
                check(active >= 0) { "AWG is stopped" }
                prepareNetwork()
                val updates = endpointUpdates?.invoke().orEmpty()
                check(handle == active) { "AWG recovery was superseded" }
                AwgNetworkBridge.refresh(active, updates)
                onComplete()
            } catch (failure: Throwable) { onFailure(failure) }
        }
    }

    fun traffic(): Pair<Long, Long> {
        val active = handle
        if (active < 0) return 0L to 0L
        val now = SystemClock.elapsedRealtime()
        if (cachedTrafficAtMillis != 0L && now - cachedTrafficAtMillis < 2_000L) {
            return cachedTraffic
        }
        val config = GoBackend.awgGetConfig(active) ?: return cachedTraffic
        var received = 0L
        var transmitted = 0L
        config.lineSequence().forEach { line ->
            when {
                line.startsWith("rx_bytes=") -> received += line.substringAfter('=').toLongOrNull() ?: 0L
                line.startsWith("tx_bytes=") -> transmitted += line.substringAfter('=').toLongOrNull() ?: 0L
            }
        }
        return (received to transmitted).also {
            cachedTraffic = it
            cachedTrafficAtMillis = now
        }
    }
}
