package pw.idrug.connections.engine.xray

import android.content.Context
import android.os.SystemClock
import hev.htproxy.TProxyService
import java.io.File
import pw.idrug.connections.vpn.logging.IDrugDiagnostics

/**
 * Owns the single HEV TUN consumer used in front of Xray's local SOCKS inbound.
 * The VPN lifecycle worker serializes ownership. During core replacement it
 * lends this owner to Xray's worker until the completion callback returns.
 */
internal class HevTunnel(
    context: Context,
    private val onExit: (HevTunnel, Int, Boolean) -> Unit = { _, _, _ -> }
) {
    private val configFile = File(context.noBackupFilesDir, CONFIG_FILE_NAME)
    private val maxSessions = HevResourcePolicy.maxSessions(
        context.getSystemService(android.app.ActivityManager::class.java)?.isLowRamDevice == true
    )

    @Volatile private var workerToken = 0L
    @Volatile private var stopRequested = false
    val isReady: Boolean
        get() = workerToken != 0L && !stopRequested && TProxyService.TProxyIsRunning()

    fun start(
        tunFd: Int,
        socksPort: Int,
        credentials: LocalProxyCredentials,
        mtu: Int,
        ipv6Enabled: Boolean,
        icmpReplyEnabled: Boolean
    ) {
        require(tunFd >= 0) { "Invalid Android TUN descriptor" }
        require(socksPort in 1..65_535) { "Invalid Xray SOCKS port" }
        check(!TProxyService.TProxyIsRunning()) { "HEV tunnel is already running" }

        val config = buildConfiguration(socksPort, credentials, mtu, ipv6Enabled, icmpReplyEnabled)
        configFile.parentFile?.mkdirs()
        configFile.writeText(config, Charsets.UTF_8)
        configFile.setReadable(false, false)
        configFile.setWritable(false, false)
        configFile.setReadable(true, true)
        configFile.setWritable(true, true)

        stopRequested = false
        val token = TProxyService.workerEvents.register { result ->
            workerToken = 0L
            onExit(this, result, stopRequested)
        }
        workerToken = token
        if (!TProxyService.TProxyStartService(configFile.absolutePath, tunFd, token)) {
            TProxyService.workerEvents.cancel(token)
            workerToken = 0L
            error("HEV refused to start")
        }
        val deadline = SystemClock.elapsedRealtime() + START_TIMEOUT_MS
        while (!TProxyService.TProxyIsRunning() && SystemClock.elapsedRealtime() < deadline) {
            Thread.sleep(START_POLL_MS)
        }
        check(TProxyService.TProxyIsRunning()) { "HEV did not become ready" }
        check(workerToken == token) { "HEV worker exited during startup" }
        IDrugDiagnostics.mark(
            "hev tunnel ready socks=127.0.0.1:$socksPort mtu=$mtu " +
                "ipv6=$ipv6Enabled icmpReply=$icmpReplyEnabled"
        )
    }

    fun stop() {
        stopRequested = true
        // Also join an already exited worker. A failed join retains ownership.
        check(TProxyService.TProxyStopService()) { "HEV did not stop cleanly" }
        workerToken = 0L
        runCatching { configFile.delete() }
        IDrugDiagnostics.mark("hev tunnel stopped")
    }

    /** Returns downloaded bytes to the device, then uploaded bytes from it. */
    fun traffic(): Pair<Long, Long> {
        val stats = runCatching { TProxyService.TProxyGetStats() }.getOrNull()
        if (stats == null || stats.size < 4) return 0L to 0L
        return stats[3].coerceAtLeast(0L) to stats[1].coerceAtLeast(0L)
    }

    private fun buildConfiguration(
        socksPort: Int,
        credentials: LocalProxyCredentials,
        mtu: Int,
        ipv6Enabled: Boolean,
        icmpReplyEnabled: Boolean
    ): String = buildString {
        appendLine("tunnel:")
        appendLine("  mtu: $mtu")
        appendLine("  ipv4: 192.0.2.2")
        if (ipv6Enabled) appendLine("  ipv6: '2001:db8::2'")
        appendLine("  icmp: '${if (icmpReplyEnabled) "reply" else "off"}'")
        appendLine("socks5:")
        appendLine("  address: 127.0.0.1")
        appendLine("  port: $socksPort")
        appendLine("  username: '${credentials.username}'")
        appendLine("  password: '${credentials.password}'")
        appendLine("  udp: 'udp'")
        // Both endpoints are ours. Send greeting/auth/request together: HEV's
        // standard handshake otherwise waits twice with MSG_MORE still set.
        appendLine("  pipeline: true")
        appendLine("misc:")
        appendLine("  task-stack-size: 86016")
        appendLine("  tcp-buffer-size: 65536")
        appendLine("  udp-recv-buffer-size: 524288")
        appendLine("  udp-copy-buffer-nums: 8")
        appendLine("  max-session-count: $maxSessions")
        appendLine("  connect-timeout: 10000")
        appendLine("  tcp-read-write-timeout: 300000")
        appendLine("  udp-read-write-timeout: 60000")
        appendLine("  log-file: null")
        appendLine("  log-level: error")
    }

    private companion object {
        const val CONFIG_FILE_NAME = "hev-socks5-tunnel.yaml"
        const val START_TIMEOUT_MS = 2_000L
        const val START_POLL_MS = 10L
    }
}
