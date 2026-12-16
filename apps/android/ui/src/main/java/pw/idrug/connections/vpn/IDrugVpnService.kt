package pw.idrug.connections.vpn

import android.Manifest
import android.app.Notification
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.VpnService
import android.os.Binder
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.SystemClock
import android.os.ParcelFileDescriptor
import android.system.OsConstants
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.model.AmneziaWgConfigSupport
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.SocketProtector
import pw.idrug.connections.engine.NativeBridge
import pw.idrug.connections.engine.TunnelRoutePolicy
import pw.idrug.connections.engine.xray.XrayConfigurationOptions
import pw.idrug.connections.engine.xray.HevTunnel
import pw.idrug.connections.engine.xray.XrayTunnelCore
import pw.idrug.connections.engine.vpn.ProxyTunnelCore
import pw.idrug.connections.engine.vpn.ProxyCoreChoice
import pw.idrug.connections.engine.util.DnsCache
import pw.idrug.connections.engine.util.LogBuffer
import kotlinx.serialization.json.Json
import pw.idrug.connections.home.HomeActivity
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.notifications.NotificationChannels
import pw.idrug.connections.storage.IDrugPreferences
import pw.idrug.connections.connection.toApplicationRoutingSelection
import pw.idrug.connections.connection.requireSafeForConnection
import pw.idrug.connections.connection.usesServerManagedRouting
import pw.idrug.connections.connection.SystemTrafficRule
import pw.idrug.connections.connection.ConnectionRecoverySnapshot
import pw.idrug.connections.connection.connectionRecoveryStage
import pw.idrug.connections.vpn.logging.IDrugDiagnostics
import pw.idrug.connections.vpn.logging.IDrugLogger
import pw.idrug.connections.vpn.logging.IDrugRuntimeProfiler
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.net.InetSocketAddress
import java.net.Proxy
import okhttp3.OkHttpClient
import okhttp3.Request

/**
 * Android VPN service using one production path:
 * Android TUN -> HEV tun2socks -> loopback SOCKS -> Xray transport.
 */
private val logger = IDrugLogger("iDrugVPN")

private data class NetworkCapabilityFingerprint(
    val transports: Int,
    val validated: Boolean,
    val notSuspended: Boolean,
    val notMetered: Boolean,
    val captivePortal: Boolean
)

class IDrugVpnService : VpnService() {
    private val subscriptionAccessStore by lazy {
        pw.idrug.connections.connection.ConnectionProfileStore(this)
    }
    private val restartJournal by lazy { VpnRestartStore(this).journal }
    private val bootCount: Int get() = android.provider.Settings.Global.getInt(
        contentResolver, android.provider.Settings.Global.BOOT_COUNT, -1)
    private data class PendingNetworkStart(val config: ProxyConfiguration, val request: Long, val nonce: Long)
    @Volatile private var pendingNetworkStart: PendingNetworkStart? = null

    /** Acknowledges ownership, not connectivity; the network callback resumes this command. */
    internal fun isAwaitingPhysicalNetwork(configurationId: java.util.UUID, nonce: Long): Boolean =
        synchronized(lifecycleStateLock) {
            val pending = pendingNetworkStart
            !serviceDestroyed && !stopping && lifecycleState == LifecycleState.CONNECTING &&
                pending != null && pending.request == lifecycleRequest.get() &&
                pending.nonce == nonce && runtimeRequestedConnectionNonce == nonce &&
                pending.config.id == configurationId
        }

    override fun onCreate() {
        super.onCreate()
        liveInstance = this
    }

    internal val activeConfigurationName: String?
        get() = currentConfig?.name?.takeIf { isRunning }

    internal val amneziaConfigurationForProbe: ProxyConfiguration?
        get() = currentConfig?.takeIf { it.outboundProtocol == OutboundProtocol.AMNEZIA_WG && hasActiveResources }

    enum class LifecycleState {
        IDLE,
        PREPARING,
        CONNECTING,
        CONNECTED,
        STOPPING,
        ERROR
    }

    @Volatile private var xrayCore: ProxyTunnelCore? = null
    @Volatile private var hevTunnel: HevTunnel? = null
    @Volatile private var amneziaWgTunnel: AmneziaWgTunnel? = null
    @Volatile private var tunFd: ParcelFileDescriptor? = null
    @Volatile private var currentConfig: ProxyConfiguration? = null
    @Volatile private var acknowledgedConnectionNonce: Long? = null
    @Volatile private var allowedApplications: List<String> = emptyList()
    @Volatile private var disallowedApplications: List<String> = emptyList()
    @Volatile private var lastTunSetupError: String? = null
    @Volatile
    private var stopping = false
    @Volatile
    var lifecycleState: LifecycleState = LifecycleState.IDLE
        private set
    @Volatile
    var lastError: String? = null
        private set
    private val json = Json { ignoreUnknownKeys = true }
    private val mainHandler = Handler(Looper.getMainLooper())
    private val networkEventThread = HandlerThread("idrug-network-events").apply { start() }
    private val networkHandler = Handler(networkEventThread.looper)
    private val lifecycleExecutor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "idrug-vpn-lifecycle").apply { isDaemon = true }
    }
    private val processOwnerToken = Any()
    @Volatile private var runtimeRequestedConnectionNonce: Long? = null
    private val lifecycleStateLock = Any()
    private val lifecycleRequest = LifecycleRequestOwner(lifecycleStateLock)
    private val networkRecoveryRetryBudget = NetworkRecoveryRetryBudget()
    private var pendingNetworkRecoveryRetry: Runnable? = null
    private val lastSocketProtectionFailure = AtomicLong(-1L)
    private val lastBestEffortBindFailure = AtomicLong(-1L)
    private val socketBinding = SelectedNetworkBinding<Network>(
        protect = { fd -> protect(fd) },
        bind = { network, fd ->
            val bound = runCatching { NativeBridge.nativeBindSocket(network.networkHandle, fd) }
                .getOrDefault(false)
            val generation = socketBindingGenerationForLog()
            if (!bound && lastBestEffortBindFailure.getAndSet(generation) != generation) {
                IDrugDiagnostics.warn("Xray optional network bind failed networkGeneration=$generation")
            }
            bound
        },
        advertise = { network ->
            // Never publish an empty underlying-network array. Android defines
            // emptyArray() as "this VPN has no underlying connectivity", which
            // black-holes traffic. null means "use the system default network".
            // AWG transfers its TUN fd to native code, so tunFd stays null.
            // A retained continuity fd also keeps the Android VPN alive while
            // engines are replaced. Both still need underlying-path updates.
            (tunFd == null && amneziaWgTunnel == null && continuityFd == null) || runCatching {
                setUnderlyingNetworks(network?.let { arrayOf(it) })
            }.getOrDefault(false)
        }
    )
    /** Latest lifecycle command consumed while an older native cleanup is pending. */
    private var pendingAfterCleanup: (() -> Unit)? = null
    private var quarantinedTransition: NativeTransitionCompletion? = null
    private var latePacketCleanup: (() -> Unit)? = null
    private var workerRecoveryUsed = false
    @Volatile private var serviceDestroyed = false
    private var lastNotificationRx = 0L
    private var lastNotificationTx = 0L
    private var lastNotificationSampleAt = 0L
    @Volatile private var activeProbeClient: OkHttpClient? = null
    private fun canRunBackgroundProbes(): Boolean =
        getSystemService(PowerManager::class.java).allowsTunnelProbes()

    // Serialize the power sample AND the write with loss/idle callbacks. A worker
    // resuming after SCREEN_ON must never apply a previously sampled "asleep".
    // During core preparation the new binding is not yet published as connected.
    private fun reconcileNativeProbes(core: ProxyTunnelCore? = xrayCore, preparingPath: Boolean = false) {
        if (core == null) return
        synchronized(networkCapabilityFingerprints) {
            if (xrayCore !== core || serviceDestroyed || stopping) return
            val usable = preparingPath || healthPathGeneration() != null
            core.physicalNetworkAvailable(usable && canRunBackgroundProbes())
        }
    }

    private fun pauseNativeProbes() {
        synchronized(networkCapabilityFingerprints) { xrayCore?.physicalNetworkAvailable(false) }
    }

    private val screenOffQuiesce = Runnable {
        if (!isDeviceInteractive()) {
            pauseNativeProbes()
            val request = lifecycleRequest.get()
            val core = xrayCore
            enqueueLifecycle {
                if (ownsLifecycleRequest(request) && !serviceDestroyed &&
                    core != null && xrayCore === core && core.isReady) {
                    core.retireIdleTransports()
                }
            }
        }
    }
    // Duplicate ownership keeps Android's VPN route installed across native engine replacement.
    @Volatile private var continuityFd: ParcelFileDescriptor? = null
    private val notificationPublisher = ConnectionNotificationPublisher()
    private val liveNotificationUpdater = object : Runnable {
        override fun run() {
            if (isRunning && currentConfig != null && isDeviceInteractive()) {
                updateNotification(currentConfig?.name.orEmpty())
                mainHandler.postDelayed(this, LIVE_NOTIFICATION_INTERVAL_MS)
            }
        }
    }

    // Tracks the physical network used by Xray and the Android VPN owner.
    @Volatile private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var lastUnderlyingNetwork: Network? = null
    private var lastUnderlyingTransports: Int = 0
    private var lastNetworkAvailable: Boolean = false
    // UI reads only these cached facts, never ConnectivityManager or native sockets.
    @Volatile private var physicalPathAvailable: Boolean? = null
    @Volatile private var recoveringPhysicalPath = false
    private var hasObservedUnderlyingNetwork: Boolean = false
    private val networkCapabilityFingerprints = mutableMapOf<Network, NetworkCapabilityFingerprint>()
    private val networkLinkFingerprints = mutableMapOf<Network, NetworkLinkFingerprint>()
    private val networkInterruptions = NetworkInterruptionTracker<Network>()
    private val networkPathRefresh = Runnable(::handleBestPathUpdate)

    // Screen state gates cosmetic sampling and requests a physical-path probe.
    private var screenStateReceiver: BroadcastReceiver? = null
    private var packageStateReceiver: BroadcastReceiver? = null
    private var sleepTimestampMillis: Long = 0L
    private val packageRoutingRefresh = Runnable {
        enqueueLifecycle {
            if (stopping || serviceDestroyed) return@enqueueLifecycle
            val config = currentConfig ?: return@enqueueLifecycle
            if (amneziaWgTunnel?.isReady == true) {
                val nonce = acknowledgedConnectionNonce ?: return@enqueueLifecycle
                rebuildTunnelForSwitch(config, lifecycleRequest.get(), nonce)
                return@enqueueLifecycle
            }
            if (xrayCore?.isReady != true || hevTunnel?.isReady != true || stopping) return@enqueueLifecycle
            val success = reapplyTunnelSettings(config)
            notifyRuntimeSettingsApplied(setOf(VpnRuntimeApplyScope.TUN), success)
            if (!success) {
                val request = lifecycleRequest.get()
                failStart(request, "Android could not safely refresh the application routing policy.")
                stopVpnBlocking(request = request, stopService = true, preserveError = true)
            }
        }
    }
    private val pendingXrayRuntimeScopes = mutableSetOf<VpnRuntimeApplyScope>()
    private val pendingXrayRuntimeScopesLock = Any()
    private val routingDescriptorReader = RoutingDescriptorReader()
    private var xrayPreferencesRegistered = false
    private val xrayRuntimeRefresh = Runnable {
        val scopes = synchronized(pendingXrayRuntimeScopesLock) {
            pendingXrayRuntimeScopes.toSet().also { pendingXrayRuntimeScopes.clear() }
        }
        if (scopes.isEmpty()) return@Runnable
        enqueueLifecycle { rebuildActiveXrayTunnel(scopes) }
    }
    private val xrayPreferencesListener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        val scope = runtimeApplyScopeForPreference(key)
        scope?.let(::scheduleXrayRuntimeRebuild)
    }

    private val hasTunnelCore: Boolean
        get() = xrayCore != null || hevTunnel != null || amneziaWgTunnel != null

    private fun startXrayPreferenceMonitoring() {
        if (xrayPreferencesRegistered) return
        getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
            .registerOnSharedPreferenceChangeListener(xrayPreferencesListener)
        xrayPreferencesRegistered = true
    }

    private fun stopXrayPreferenceMonitoring() {
        mainHandler.removeCallbacks(xrayRuntimeRefresh)
        synchronized(pendingXrayRuntimeScopesLock) {
            pendingXrayRuntimeScopes.clear()
        }
        if (!xrayPreferencesRegistered) return
        getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
            .unregisterOnSharedPreferenceChangeListener(xrayPreferencesListener)
        xrayPreferencesRegistered = false
    }

    private fun scheduleXrayRuntimeRebuild(scope: VpnRuntimeApplyScope) {
        if (xrayCore == null || stopping) return
        // Coalesce a burst without losing a more expensive component update.
        synchronized(pendingXrayRuntimeScopesLock) {
            pendingXrayRuntimeScopes += scope
        }
        mainHandler.removeCallbacks(xrayRuntimeRefresh)
        mainHandler.postDelayed(xrayRuntimeRefresh, XRAY_SETTINGS_REBUILD_DELAY_MS)
    }

    /** Reconfigure on the stable SOCKS port, replacing packets only when needed. */
    private fun rebuildActiveXrayTunnel(scopes: Set<VpnRuntimeApplyScope>) {
        if (stopping) return
        val request = lifecycleRequest.get()
        val config = currentConfig ?: return
        val core = xrayCore ?: return
        if (!ownsLifecycleRequest(request)) return
        IDrugDiagnostics.mark("runtime apply scopes=${scopes.sortedBy { it.ordinal }}")

        val rebuildTun = VpnRuntimeApplyScope.TUN in scopes || VpnRuntimeApplyScope.WEBSITE in scopes
        var applied = true
        var packetsReplaced = false
        if (scopes.any { it == VpnRuntimeApplyScope.ROUTING ||
                it == VpnRuntimeApplyScope.XRAY || rebuildTun
            }
        ) {
            applied = reconfigureActiveXray(core, config) { packetsReplaced = true }
        }
        if (applied && !packetsReplaced && rebuildTun) {
            applied = reapplyTunnelSettings(config)
        } else if (applied && !packetsReplaced && VpnRuntimeApplyScope.HEV in scopes) {
            applied = reapplyHevSettings()
        }
        notifyRuntimeSettingsApplied(scopes, applied)
        if (stopping) return // A timed-out native operation still owns its resources.
        if (!applied && (core.isReady != true || hevTunnel?.isReady != true)) {
            // A failed TUN/HEV replacement or an Xray rollback failure leaves
            // no usable packet path. Never publish CONNECTED with a black hole;
            // rebuild the complete generation from the persisted source config.
            val nonce = acknowledgedConnectionNonce ?: return
            IDrugDiagnostics.warn("runtime apply left pipeline unhealthy; rebuilding")
            rebuildTunnelForSwitch(config, request, nonce)
        }
    }

    private fun reconfigureActiveXray(
        core: ProxyTunnelCore,
        config: ProxyConfiguration,
        onPacketsReplaced: () -> Unit
    ): Boolean {
        val request = lifecycleRequest.get()
        val completion = nativeTransitionCompletion()
        core.reconfigure(
            configuration = config,
            options = xrayOptions(config),
            routingDescriptor = loadRoutingDescriptor(),
            quiescePackets = ::quiescePacketPath,
            resumePackets = {
                completion.requireCurrent(ownsLifecycleRequest(request))
                check(reapplyTunnelSettings(config)) { "Packet generation replacement failed" }
                onPacketsReplaced()
            },
            onComplete = { completion.finish() },
            onFailure = { completion.finish(it) }
        )
        if (!awaitPacketTransition(completion, request)) return false
        val applied = completion.failure == null && core.isReady && hevTunnel?.isReady == true
        if (!applied) IDrugDiagnostics.error("xray runtime reconfigure failed", completion.failure)
        return applied
    }

    private fun nativeTransitionCompletion() = NativeTransitionCompletion { completed ->
        if (!lifecycleExecutor.isShutdown) enqueueLifecycle {
            if (quarantinedTransition === completed) {
                quarantinedTransition = null
                stopping = false
                val request = lifecycleRequest.get()
                val config = currentConfig
                val nonce = runtimeRequestedConnectionNonce
                if (!serviceDestroyed && pendingAfterCleanup == null && config != null && nonce != null) {
                    deferUntilCleanup(request) { startVpnBlocking(config, request, nonce) }
                }
                // Completion releases the old operation's ownership. Only now
                // can cleanup and the newest deferred command touch its TUN.
                stopVpnBlocking(request, stopService = true, preserveError = true,
                    restartAfterCleanup = pendingAfterCleanup != null)
            }
        }
    }

    private fun awaitPacketTransition(completion: NativeTransitionCompletion, request: Long): Boolean {
        if (completion.await(STACK_OPERATION_TIMEOUT_SECONDS, TimeUnit.SECONDS)) return true
        quarantinedTransition = completion
        stopping = true
        failStart(request, "Native network transition timed out; waiting for safe cleanup")
        return false
    }

    private fun newHevTunnel() = HevTunnel(this) { owner, result, expected ->
        if (!lifecycleExecutor.isShutdown) enqueueLifecycle {
            if (hevTunnel !== owner) return@enqueueLifecycle
            latePacketCleanup?.let { cleanup ->
                latePacketCleanup = null
                stopping = false
                cleanup()
                return@enqueueLifecycle
            }
            if (expected || stopping || serviceDestroyed) return@enqueueLifecycle
            val request = lifecycleRequest.get()
            failStart(request, "Packet worker stopped (code $result)")
            // One event-driven recovery per connection, never a retry loop.
            if (!workerRecoveryUsed && xrayCore?.isReady == true && tunFd != null) {
                workerRecoveryUsed = true
                if (reapplyHevSettings(allowStopped = true) && ownsLifecycleRequest(request)) {
                    lifecycleState = LifecycleState.CONNECTED
                    lastError = null
                    showForegroundNotification(currentConfig?.name.orEmpty(), true, request)
                    notifyTunnelStateChanged()
                }
            }
        }
    }

    // Binder for activity communication
    private val binder = LocalBinder()

    inner class LocalBinder : Binder() {
        val service: IDrugVpnService get() = this@IDrugVpnService
    }

    override fun onBind(intent: Intent?): IBinder {
        return if (intent?.action == SERVICE_INTERFACE) {
            // System binding for VPN
            super.onBind(intent)!!
        } else {
            // Activity binding
            binder
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        IDrugDiagnostics.mark("service onStartCommand action=${intent?.action} flags=$flags startId=$startId")
        when (intent?.action) {
            ACTION_START -> queueValidatedConfig(
                intent = intent,
                startId = startId,
                preferInPlaceSwitch = false
            )
            ACTION_STOP -> queueStop(startId)
            ACTION_REFRESH_NOTIFICATION -> {
                if (lifecycleState == LifecycleState.CONNECTED && isRunning) {
                    refreshNotificationSettings()
                } else if (hasActiveResources) {
                    // An exhausted failover retains a foreground VPN route until retry/STOP.
                    showForegroundNotification(currentConfig?.name.orEmpty(), connected = false, request = lifecycleRequest.get())
                } else {
                    // Do not retain a service created solely for a stale
                    // refresh request.
                    stopSelfResult(startId)
                }
            }
            ACTION_SWITCH_CONFIG -> queueValidatedConfig(
                intent = intent,
                startId = startId,
                preferInPlaceSwitch = true
            )
            null -> restoreAfterProcessDeath(startId)
            else -> if (!hasActiveResources) stopSelfResult(startId)
        }
        // Android may recreate a killed foreground service. The journal, not
        // a stale redelivered Intent, decides whether and what may be restored.
        return if (intent == null || runtimeRequestedConnectionNonce != null || hasActiveResources) START_STICKY else START_NOT_STICKY
    }

    private fun restoreAfterProcessDeath(startId: Int) {
        if (hasActiveResources || lifecycleState == LifecycleState.PREPARING ||
            lifecycleState == LifecycleState.CONNECTING) return
        // Meet the foreground deadline before reading/decrypting stored profiles.
        promoteToForeground(getString(pw.idrug.connections.R.string.app_name), connected = false)
        val expectedRequest = lifecycleRequest.get()
        enqueueLifecycle {
            if (!ownsLifecycleRequest(expectedRequest) || serviceDestroyed) return@enqueueLifecycle
            try {
                val saved = synchronized(lifecycleStateLock) {
                    if (!ownsLifecycleRequest(expectedRequest)) return@enqueueLifecycle
                    restartJournal.claimRestart(bootCount, SystemClock.elapsedRealtime())
                } ?: error("No eligible VPN restart intent")
                check(VpnService.prepare(this) == null) { "VPN permission is no longer available" }
                check(pw.idrug.connections.play.PlayConsentStore.accepted(this)) { "VPN consent is required" }
                val store = subscriptionAccessStore
                val entry = store.profileNames().firstNotNullOfOrNull { name ->
                    if (store.isConnectionBlocked(name)) null else store.loadProfiles(name)
                        .firstOrNull { it.id.toString() == saved.configurationId }?.let { name to it }
                } ?: error("Saved VPN profile was removed or access was revoked")
                check(pw.idrug.connections.play.PlayTunnelPolicy.accepts(entry.second))
                val routing = store.loadRoutingSettings(pw.idrug.connections.connection.GLOBAL_APP_ROUTING_KEY, entry.first)
                routing.requireSafeForConnection()
                val apps = routing.toApplicationRoutingSelection()
                fun fresh(config: ProxyConfiguration): ProxyConfiguration =
                    config.copy(resolvedIP = null, chain = config.chain?.map(::fresh))
                synchronized(lifecycleStateLock) {
                    if (!ownsLifecycleRequest(expectedRequest) || serviceDestroyed) return@enqueueLifecycle
                    val request = queueConfig(fresh(entry.second), SystemClock.elapsedRealtimeNanos().coerceAtLeast(1),
                        apps.allowed, apps.disallowed, preferInPlaceSwitch = false, restoringProcess = true)
                        ?: error("Saved VPN access was revoked")
                    store.runningProfileName = entry.first
                    IDrugDiagnostics.mark("service process recovery accepted request=$request")
                }
            } catch (failure: Exception) {
                synchronized(lifecycleStateLock) {
                    if (!ownsLifecycleRequest(expectedRequest)) return@enqueueLifecycle
                    // A failed durable claim never starts native resources and must not
                    // erase the existing crash-loop accounting as a side effect.
                    if (failure !is VpnIntentPersistenceException) clearRestartIntent()
                    lastError = failure.message
                    lifecycleState = LifecycleState.IDLE
                    runtimeRequestedConnectionNonce = null
                }
                IDrugDiagnostics.warn("service process recovery declined: ${failure.javaClass.simpleName}")
                notifyTunnelStateChanged()
                mainHandler.post {
                    synchronized(lifecycleStateLock) {
                        if (ownsLifecycleRequest(expectedRequest) && !hasActiveResources) {
                            stopForeground(STOP_FOREGROUND_REMOVE)
                            stopSelfResult(startId)
                        }
                    }
                }
            }
        }
    }

    private fun clearRestartIntent() {
        if (serviceDestroyed) return // never erase a replacement service's intent
        runCatching { restartJournal.clear() }
            .onFailure { IDrugDiagnostics.error("Unable to clear VPN restart intent", it) }
    }

    /**
     * Validates the complete START/SWITCH envelope before foreground promotion.
     * A malformed command delivered through startForegroundService must either
     * leave an already-owned tunnel untouched or stop the otherwise empty
     * service immediately; it must never create a stray foreground instance.
     */
    private fun queueValidatedConfig(
        intent: Intent,
        startId: Int,
        preferInPlaceSwitch: Boolean
    ) {
        val connectionNonce = intent.getLongExtra(EXTRA_CONNECTION_NONCE, 0L)
        if (!VpnLifecyclePolicy.isValidConnectionNonce(connectionNonce)) {
            rejectInvalidConfigCommand(startId, "Missing connection request nonce")
            return
        }
        val configJson = intent.getStringExtra(EXTRA_CONFIG)
        val config = configJson?.let { encoded ->
            runCatching {
                json.decodeFromString(ProxyConfiguration.serializer(), encoded)
            }.getOrNull()
        }
        if (config == null) {
            rejectInvalidConfigCommand(
                startId,
                "Invalid or missing configuration",
                acceptedNonce = connectionNonce
            )
            return
        }
        val playRejection = when {
            !pw.idrug.connections.play.PlayConsentStore.accepted(this) -> pw.idrug.connections.R.string.play_vpn_consent_required
            !pw.idrug.connections.play.PlayTunnelPolicy.accepts(config) -> pw.idrug.connections.R.string.play_encrypted_tunnel_required
            else -> null
        }
        if (playRejection != null) {
            rejectInvalidConfigCommand(startId, getString(playRejection), acceptedNonce = connectionNonce)
            return
        }
        val routing = runCatching {
            intent.getStringArrayListExtra(EXTRA_ALLOWED_APPLICATIONS).orEmpty() to
                intent.getStringArrayListExtra(EXTRA_DISALLOWED_APPLICATIONS).orEmpty()
        }.getOrNull()
        if (routing == null) {
            rejectInvalidConfigCommand(
                startId,
                "Invalid application routing payload",
                acceptedNonce = connectionNonce
            )
            return
        }

        // startForegroundService() gives the service a strict deadline. This
        // is now safe because the complete command envelope is valid.
        promoteToForeground(config.name, connected = false)
        val acceptedRequest = try { queueConfig(
            config = config,
            connectionNonce = connectionNonce,
            requestedAllowed = routing.first,
            requestedDisallowed = routing.second,
            preferInPlaceSwitch = preferInPlaceSwitch
        ) } catch (failure: Exception) {
            rejectInvalidConfigCommand(startId, "Could not persist connection intent", acceptedNonce = connectionNonce)
            return
        }
        if (acceptedRequest == null) {
            rejectInvalidConfigCommand(startId,
                getString(pw.idrug.connections.R.string.subscription_device_limit_blocked),
                acceptedNonce = connectionNonce)
        }
    }

    private fun rejectInvalidConfigCommand(
        startId: Int,
        reason: String,
        acceptedNonce: Long? = null
    ) {
        logger.error("[VPN] $reason")
        IDrugDiagnostics.error("service rejected config command: $reason")
        if (acceptedNonce != null) {
            rejectedConnectionCommand = RejectedConnectionCommand(acceptedNonce, reason)
        }
        val hasOwnedLifecycle = synchronized(lifecycleStateLock) {
            lifecycleState == LifecycleState.PREPARING ||
                lifecycleState == LifecycleState.CONNECTING ||
                lifecycleState == LifecycleState.CONNECTED ||
                lifecycleState == LifecycleState.STOPPING ||
                hasTunnelCore || tunFd != null || continuityFd != null || stopping
        }
        if (!hasOwnedLifecycle) {
            synchronized(lifecycleStateLock) {
                lifecycleState = LifecycleState.IDLE
                lastError = reason
                // When the nonce itself was valid, acknowledge the rejected
                // envelope so a waiting controller can observe IDLE+error and
                // fail immediately instead of waiting for its 40s deadline.
                runtimeRequestedConnectionNonce = acceptedNonce
            }
            // A retained controller bind is released from the terminal IDLE
            // broadcast; without it, rejecting a cold command could keep this
            // otherwise empty Service instance alive.
            notifyTunnelStateChanged()
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelfResult(startId)
        } else {
            // A rejected switch must complete its command without tearing down
            // an unrelated, still-owned active tunnel.
            showForegroundNotification(currentConfig?.name, isRunning, lifecycleRequest.get())
            notifyTunnelStateChanged()
        }
    }

    override fun onDestroy() {
        serviceDestroyed = true
        processOwnership.cancelWait(processOwnerToken)
        if (liveInstance === this) liveInstance = null
        IDrugDiagnostics.warn("service onDestroy core=$hasTunnelCore tunFd=${tunFd != null}")
        val destroyRequest = if (!lifecycleExecutor.isShutdown) {
            synchronized(lifecycleStateLock) {
                activeProbeClient?.dispatcher?.cancelAll()
                lifecycleRequest.incrementAndGet()
            }
        } else {
            null
        }
        if (destroyRequest != null) {
            enqueueLifecycle {
                if (hasActiveResources) {
                    stopVpnBlocking(request = destroyRequest, stopService = false)
                } else {
                    stopNetworkMonitoring()
                    stopScreenStateMonitoring()
                    stopPackageStateMonitoring()
                    stopXrayPreferenceMonitoring()
                    networkEventThread.quitSafely()
                    lifecycleExecutor.shutdown()
                    processOwnership.cancelWait(processOwnerToken)
                    processOwnership.release(processOwnerToken)
                }
            }
            // A native transition may still own resources. Its completion is
            // allowed to enqueue the final cleanup after Android destroys UI/service.
        }
        super.onDestroy()
    }

    override fun onRevoke() {
        // VPN permission revoked by user or system
        logger.debug("[VPN] Permission revoked, stopping")
        IDrugDiagnostics.warn("service onRevoke")
        queueStop(stopStartId = null)
    }

    private fun queueConfig(
        config: ProxyConfiguration,
        connectionNonce: Long,
        requestedAllowed: List<String>,
        requestedDisallowed: List<String>,
        preferInPlaceSwitch: Boolean,
        restoringProcess: Boolean = false
    ): Long? {
        val (request, switchInPlace) = synchronized(lifecycleStateLock) {
            if (subscriptionAccessStore.isConfigurationBlocked(config.id)) return null
            // Persist accepted intent before creating native resources. Automatic
            // switches and process restores must not reset the crash-loop budget.
            try {
                restartJournal.remember(config.id.toString(), bootCount, SystemClock.elapsedRealtime(),
                    preserveBudget = restoringProcess)
            } catch (failure: VpnIntentPersistenceException) {
                IDrugDiagnostics.warn("connection intent persistence rejected")
                throw failure
            }
            notificationHealth = null
            pendingNetworkStart = null
            recoveringPhysicalPath = false
            activeProbeClient?.dispatcher?.cancelAll()
            val routingUnchanged = requestedAllowed == allowedApplications &&
                requestedDisallowed == disallowedApplications
            val serviceAlreadyOwnsVpn = lifecycleState == LifecycleState.PREPARING ||
                lifecycleState == LifecycleState.CONNECTING ||
                lifecycleState == LifecycleState.CONNECTED ||
                hasTunnelCore || tunFd != null || continuityFd != null
            // START always means a cold/full ownership path. Only an explicit
            // SWITCH may preserve the TUN while rebuilding the complete native
            // generation. Inferring SWITCH from currentConfig allowed stale
            // resources to redirect a fresh start into the wrong lifecycle.
            val shouldSwitch = VpnLifecyclePolicy.shouldSwitchGeneration(
                explicitSwitch = preferInPlaceSwitch,
                routingUnchanged = routingUnchanged,
                serviceOwnsVpn = serviceAlreadyOwnsVpn
            )

            if (!shouldSwitch) {
                // Routing belongs to the same request token as the full start.
                // A stale stop finalizer is forbidden from clearing these lists.
                allowedApplications = requestedAllowed
                disallowedApplications = requestedDisallowed
            }
            val nextRequest = lifecycleRequest.incrementAndGet()
            cancelNetworkRecoveryRetry()
            lifecycleState = if (shouldSwitch) {
                LifecycleState.CONNECTING
            } else {
                LifecycleState.PREPARING
            }
            lastError = null
            // Publish the accepted nonce last. A controller that observes it
            // must also observe the PREPARING/CONNECTING state written above,
            // never the previous terminal IDLE state.
            runtimeRequestedConnectionNonce = connectionNonce
            nextRequest to shouldSwitch
        }
        showForegroundNotification(config.name, connected = false, request = request)
        notifyTunnelStateChanged()
        enqueueLifecycle {
            if (request != lifecycleRequest.get()) return@enqueueLifecycle
            if (switchInPlace) {
                switchVpnBlocking(config, request, connectionNonce)
            } else {
                startVpnBlocking(config, request, connectionNonce)
            }
        }
        return request
    }

    private fun queueStop(stopStartId: Int?) {
        val request = synchronized(lifecycleStateLock) {
            clearRestartIntent()
            pendingNetworkStart = null
            recoveringPhysicalPath = false
            activeProbeClient?.dispatcher?.cancelAll()
            lifecycleRequest.incrementAndGet().also {
                lifecycleState = LifecycleState.STOPPING
                // Publish nonce invalidation after STOPPING for the same
                // cross-thread ordering guarantee as accepted START/SWITCH.
                runtimeRequestedConnectionNonce = null
            }
        }
        notifyTunnelStateChanged()
        enqueueLifecycle {
            if (request != lifecycleRequest.get()) return@enqueueLifecycle
            stopVpnBlocking(request = request, stopServiceStartId = stopStartId)
        }
    }

    /** A callback racing final executor shutdown is stale, never a process crash. */
    private fun enqueueLifecycle(task: Runnable): Boolean = try {
        lifecycleExecutor.execute(task)
        true
    } catch (_: java.util.concurrent.RejectedExecutionException) {
        if (!serviceDestroyed) IDrugDiagnostics.warn("lifecycle callback arrived after executor shutdown")
        false
    }

    private fun ownsLifecycleRequest(request: Long): Boolean =
        request == lifecycleRequest.get()

    private fun updateLifecycleIfOwned(request: Long, update: () -> Unit): Boolean =
        lifecycleRequest.publishIfCurrent(request, update)

    /** Keep only the newest command while native cleanup retains global lwIP state. */
    private fun deferUntilCleanup(request: Long, command: () -> Unit) {
        if (!ownsLifecycleRequest(request)) return
        pendingAfterCleanup = command
        IDrugDiagnostics.warn("lifecycle request=$request deferred until cleanup")
    }

    private fun resumeAfterCleanup() {
        val pending = pendingAfterCleanup ?: return
        pendingAfterCleanup = null
        if (!lifecycleExecutor.isShutdown) {
            runCatching { enqueueLifecycle(pending) }
                .onFailure { IDrugDiagnostics.error("deferred lifecycle request rejected", it) }
        }
    }

    private fun switchVpnBlocking(
        config: ProxyConfiguration,
        request: Long,
        connectionNonce: Long
    ) {
        if (!ownsLifecycleRequest(request)) return
        if (stopping) {
            deferUntilCleanup(request) {
                switchVpnBlocking(config, request, connectionNonce)
            }
            return
        }
        if (xrayCore?.choice?.let { it != selectedCore() } == true) {
            rebuildTunnelForSwitch(config, request, connectionNonce)
            return
        }
        if (
            currentConfig?.outboundProtocol == OutboundProtocol.AMNEZIA_WG ||
            config.outboundProtocol == OutboundProtocol.AMNEZIA_WG
        ) {
            rebuildTunnelForSwitch(config, request, connectionNonce)
            return
        }
        val core = xrayCore
        if (core == null || tunFd == null || hevTunnel?.isReady != true || !core.isReady) {
            IDrugDiagnostics.warn("switchVpn no ready Xray pipeline; falling back to full start")
            startVpnBlocking(config, request, connectionNonce)
            return
        }

        val previousConfig = currentConfig
        val effectiveConfig = config

        val completion = nativeTransitionCompletion()
        IDrugDiagnostics.mark(
            "switchVpn begin name=${effectiveConfig.name} endpoint=${effectiveConfig.connectAddress}:${effectiveConfig.serverPort}"
        )
        core.reconfigure(
            configuration = effectiveConfig,
            options = xrayOptions(effectiveConfig),
            routingDescriptor = loadRoutingDescriptor(),
            quiescePackets = ::quiescePacketPath,
            resumePackets = {
                completion.requireCurrent(ownsLifecycleRequest(request))
                check(reapplyTunnelSettings(effectiveConfig)) { "Packet generation replacement failed" }
            },
            onComplete = { completion.finish() },
            onFailure = { completion.finish(it) }
        )
        if (!awaitPacketTransition(completion, request)) return
        if (!ownsLifecycleRequest(request)) return
        val switchFailure = completion.failure

        if (switchFailure != null || !core.isReady || hevTunnel?.isReady != true) {
            IDrugDiagnostics.error("switchVpn failed; previous Xray config retained", switchFailure)
            previousConfig?.let {
                currentConfig = it
                try {
                    restartJournal.remember(it.id.toString(), bootCount, SystemClock.elapsedRealtime(), preserveBudget = true)
                } catch (_: VpnIntentPersistenceException) {
                    // A failed rollback intent must never authorize restoring the rejected target.
                    clearRestartIntent()
                    IDrugDiagnostics.warn("switch rollback intent persistence failed")
                }
            }
            failStart(request, switchFailure?.message ?: "Xray profile switch timed out")
            if (!core.isReady || hevTunnel?.isReady != true) {
                stopVpnBlocking(request = request, stopService = true, preserveError = true)
            }
            return
        }

        currentConfig = effectiveConfig
        DnsCache.setActiveProxyDomain(effectiveConfig.serverAddress)

        if (!ensureRuntimeMonitoring(request)) return
        val publishedConnected = updateLifecycleIfOwned(request) {
            lifecycleState = LifecycleState.CONNECTED
            lastError = null
            acknowledgedConnectionNonce = connectionNonce
        }
        if (!publishedConnected) return
        IDrugRuntimeProfiler.recordVpnConnected()
        showForegroundNotification(effectiveConfig.name, connected = true, request = request)
        notifyTunnelStateChanged()
        IDrugDiagnostics.mark("switchVpn complete name=${effectiveConfig.name}")
    }

    private fun rebuildTunnelForSwitch(
        config: ProxyConfiguration,
        request: Long,
        connectionNonce: Long
    ) {
        val requestedAllowed = allowedApplications
        val requestedDisallowed = disallowedApplications
        stopVpnBlocking(
            request = request,
            stopService = false,
            restartAfterCleanup = true
        )
        if (!ownsLifecycleRequest(request)) return
        val restart = {
            if (updateLifecycleIfOwned(request) {
                    allowedApplications = requestedAllowed
                    disallowedApplications = requestedDisallowed
                }) {
                startVpnBlocking(config, request, connectionNonce)
            }
        }
        if (stopping) {
            deferUntilCleanup(request, restart)
        } else {
            restart()
        }
    }

    private fun startVpnBlocking(
        config: ProxyConfiguration,
        request: Long,
        connectionNonce: Long
    ) {
        if (!ownsLifecycleRequest(request) || serviceDestroyed) return
        if (!processOwnership.acquire(processOwnerToken) {
                enqueueLifecycle { startVpnBlocking(config, request, connectionNonce) }
            }) {
            IDrugDiagnostics.mark("startVpn waiting for previous service native cleanup")
            return
        }
        IDrugDiagnostics.mark("startVpn begin name=${config.name} endpoint=${config.serverAddress}:${config.serverPort} ${IDrugDiagnostics.deviceSnapshot()}")
        if (stopping) {
            deferUntilCleanup(request) {
                startVpnBlocking(config, request, connectionNonce)
            }
            return
        }
        amneziaWgTunnel?.let { oldTunnel ->
            runCatching(oldTunnel::stop)
                .onFailure { IDrugDiagnostics.error("previous AmneziaWG stop failed", it) }
            amneziaWgTunnel = null
        }
        val previousCore = xrayCore
        previousCore?.let { oldCore ->
            IDrugDiagnostics.warn("startVpn stopping existing Xray core tunFd=${tunFd != null}")
            hevTunnel?.let { oldHev ->
                runCatching(oldHev::stop)
                    .onFailure {
                        IDrugDiagnostics.error("previous HEV stop failed", it)
                        failStart(request, "Previous packet generation could not be stopped")
                        return
                    }
            }
            hevTunnel = null
            xrayCore = null
            val oldFd = tunFd
            tunFd = null
            if (!stopXrayAndAwait(
                    request = request,
                    core = oldCore,
                    fd = oldFd,
                    stopServiceOnLateCompletion = true,
                    preserveErrorOnLateCompletion = true,
                    timeoutMessage = "Previous Xray tunnel did not stop in time"
                )
            ) {
                return
            }
            stopping = false
            if (!ownsLifecycleRequest(request)) return
        }
        if (findUnderlyingNetwork() == null) {
            awaitPhysicalNetwork(config, request, connectionNonce)
            return
        }
        pendingNetworkStart = null
        if (config.outboundProtocol == OutboundProtocol.AMNEZIA_WG) {
            startAmneziaWgBlocking(config, request, connectionNonce)
            return
        }

        workerRecoveryUsed = false
        currentConfig = config
        DnsCache.setActiveProxyDomain(config.serverAddress)

        val prefs = currentPreferences()

        // Register protection and the physical path before Xray starts. The
        // local SOCKS endpoint can be prepared without owning Android's VPN
        // slot, which avoids a black-hole interval after Builder.establish().
        SocketProtector.setProtector(
            // libXray's DialerController contract is socket protection. Do not
            // make a best-effort physical-network bind part of that success
            // condition: returning false aborts Xray's dial completely.
            fdFn = { fd -> protectSocket(fd) },
            socketFn = { protect(it) },
            datagramFn = { protect(it) }
        )

        // Set the underlying physical network for DnsCache so DNS resolution
        // bypasses the VPN tunnel.
        val initialNetwork = findUnderlyingNetwork()
        if (initialNetwork == null) {
            awaitPhysicalNetwork(config, request, connectionNonce)
            return
        }
        if (!socketBinding.select(initialNetwork)) {
            failStart(request, "Android could not select a usable physical network")
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return
        }
        DnsCache.setUnderlyingNetwork(initialNetwork)

        val publishedConnecting = updateLifecycleIfOwned(request) {
            lifecycleState = LifecycleState.CONNECTING
        }
        if (publishedConnecting) {
            notifyTunnelStateChanged()
        }

        // Wire logger sink so logger.info/.warning/.error forward to the
        // user-facing log buffer.
        IDrugLogger.logSink = { message, level ->
            LogBuffer.append(message, level)
        }

        val effectiveConfig = config
        logger.debug(
            "[VPN] Starting tunnel to ${config.serverAddress}:${config.serverPort} " +
                "via ${config.outboundProtocol.displayName}"
        )

        val xrayReadyLatch = CountDownLatch(1)
        var startFailure: Throwable? = null
        val core: ProxyTunnelCore = XrayTunnelCore(this)
        xrayCore = core
        reconcileNativeProbes(core, preparingPath = true)
        val prewarmStartedAt = SystemClock.elapsedRealtime()
        IDrugDiagnostics.mark("startVpn xray prewarm begin")
        core.start(
            configuration = effectiveConfig,
            options = xrayOptions(effectiveConfig),
            routingDescriptor = loadRoutingDescriptor(),
            onStarted = { xrayReadyLatch.countDown() },
            onFailure = {
                startFailure = it
                xrayReadyLatch.countDown()
            }
        )
        val xrayStarted = try {
            xrayReadyLatch.await(STACK_OPERATION_TIMEOUT_SECONDS, TimeUnit.SECONDS)
        } catch (e: InterruptedException) {
            Thread.currentThread().interrupt()
            startFailure = e
            false
        }
        if (!xrayStarted || startFailure != null || !core.isReady) {
            val reason = startFailure?.message ?: "Xray tunnel initialization timed out"
            failStart(request, reason)
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return
        }
        IDrugDiagnostics.mark(
            "startVpn xray prewarm ready elapsedMs=${SystemClock.elapsedRealtime() - prewarmStartedAt}"
        )
        // A STOP/SWITCH may arrive while native startup is completing. Never
        // take over Android's VPN slot for a superseded request.
        if (!ownsLifecycleRequest(request)) {
            IDrugDiagnostics.warn("startVpn prewarm superseded before establish request=$request")
            return
        }

        val handoverStartedAt = SystemClock.elapsedRealtime()
        val fd = buildTunInterface() ?: run {
            logger.error("[VPN] Failed to set tunnel settings: Failed to establish TUN interface")
            IDrugDiagnostics.error("startVpn establish failed")
            failStart(
                request,
                lastTunSetupError
                    ?: "Android could not establish the VPN interface. Another VPN may own the slot."
            )
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return
        }
        tunFd = fd
        retainContinuity(fd)
        IDrugDiagnostics.mark("startVpn establish ok fdHash=${System.identityHashCode(fd)}")

        val hev = newHevTunnel()
        hevTunnel = hev
        val hevStarted = runCatching {
            hev.start(
                tunFd = fd.fd,
                socksPort = core.localProxyPort(),
                credentials = core.localCredentials,
                mtu = BuildConfig.TUNNEL_MTU,
                ipv6Enabled = false,
                icmpReplyEnabled = prefs.getBoolean(
                    SystemTrafficRule.ICMP_BYPASS.preferenceKey,
                    SystemTrafficRule.ICMP_BYPASS.defaultEnabled
                )
            )
        }.onFailure { startFailure = it }.isSuccess
        if (!hevStarted || startFailure != null || !hev.isReady) {
            val reason = startFailure?.message ?: "Packet tunnel initialization failed"
            failStart(request, reason)
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return
        }
        IDrugDiagnostics.mark(
            "startVpn handover ready elapsedMs=${SystemClock.elapsedRealtime() - handoverStartedAt}"
        )
        if (!ensureRuntimeMonitoring(request)) return
        val publishedConnected = updateLifecycleIfOwned(request) {
            lifecycleState = LifecycleState.CONNECTED
            lastError = null
            acknowledgedConnectionNonce = connectionNonce
        }
        if (!publishedConnected) return
        reconcileNativeProbes()
        IDrugRuntimeProfiler.recordVpnConnected()
        showForegroundNotification(config.name, connected = true, request = request)
        notifyTunnelStateChanged()
        startXrayPreferenceMonitoring()
        IDrugDiagnostics.mark("startVpn engine=${core.choice.preference}-hev ready ipv4")

        // Both monitors start in ensureRuntimeMonitoring().
    }

    /** A radio outage during startup is a pending request, not a failed profile. */
    private fun awaitPhysicalNetwork(config: ProxyConfiguration, request: Long, nonce: Long) {
        if (!ownsLifecycleRequest(request) || serviceDestroyed) return
        currentConfig = config
        pendingNetworkStart = PendingNetworkStart(config, request, nonce)
        socketBinding.select(null)
        DnsCache.setUnderlyingNetwork(null)
        updateLifecycleIfOwned(request) { lifecycleState = LifecycleState.CONNECTING }
        startNetworkMonitoring()
        startScreenStateMonitoring()
        if (networkCallback == null) {
            failStart(request, "Android could not register physical network monitoring")
            stopVpnBlocking(request, preserveError = true)
            return
        }
        publishPhysicalPathAvailability(false)
        notifyTunnelStateChanged()
        // Close the register/snapshot race if the radio has already returned.
        networkHandler.removeCallbacks(networkPathRefresh)
        networkHandler.post(networkPathRefresh)
    }

    private fun startAmneziaWgBlocking(
        config: ProxyConfiguration,
        request: Long,
        connectionNonce: Long
    ) {
        val rawConfig = config.amneziaWgConfig
        if (rawConfig.isNullOrBlank()) {
            failStart(request, "AmneziaWG profile has no configuration")
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return
        }
        val resolvingNetwork = findUnderlyingNetwork() ?: run {
            awaitPhysicalNetwork(config, request, connectionNonce)
            return
        }
        val parsed = runCatching {
            DnsCache.setUnderlyingNetwork(resolvingNetwork)
            val runtimeConfig = AmneziaWgConfigSupport.withBackgroundKeepalive(rawConfig)
            AmneziaWgConfigSupport.parseForEngine(AmneziaWgConfigSupport.resolveEndpoints(runtimeConfig) { host ->
                kotlinx.coroutines.runBlocking {
                    DnsCache.resolveAllAsync(host, timeoutMillis = 4_000, requireUnderlyingNetwork = true)
                }.firstOrNull() ?: error("AmneziaWG endpoint DNS resolution failed")
            })
        }
            .getOrElse { failure ->
                if (findUnderlyingNetwork() != resolvingNetwork) {
                    awaitPhysicalNetwork(config, request, connectionNonce)
                    return
                }
                failStart(request, failure.message ?: "Invalid AmneziaWG configuration")
                stopVpnBlocking(request = request, stopService = true, preserveError = true)
                return
            }
        val awgInterface = parsed.getInterface()
        if (awgInterface.addresses.none { it.address is java.net.Inet4Address } ||
            parsed.peers.any { it.endpoint.orElse(null)?.host?.contains(':') == true }) {
            failStart(request, "AmneziaWG requires an IPv4 tunnel address and IPv4 endpoints")
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return
        }

        currentConfig = config
        DnsCache.setActiveProxyDomain(config.serverAddress)
        IDrugLogger.logSink = { message, level -> LogBuffer.append(message, level) }
        val selectedNetwork = findUnderlyingNetwork()
        if (selectedNetwork == null) {
            awaitPhysicalNetwork(config, request, connectionNonce)
            return
        }
        if (!socketBinding.select(selectedNetwork)) {
            failStart(request, "Android could not select a usable physical network")
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return
        }
        val awgSelection = socketBinding.snapshot()
        DnsCache.setUnderlyingNetwork(selectedNetwork)
        if (updateLifecycleIfOwned(request) { lifecycleState = LifecycleState.CONNECTING }) {
            notifyTunnelStateChanged()
        }

        val endpointsResolved = (0 until AWG_DNS_RESOLUTION_ATTEMPTS).any { attempt ->
            val allResolved = parsed.peers.all { peer ->
                peer.endpoint.orElse(null)?.resolved?.orElse(null) != null || peer.endpoint.isEmpty
            }
            if (!allResolved && attempt + 1 < AWG_DNS_RESOLUTION_ATTEMPTS) {
                try {
                    Thread.sleep(AWG_DNS_RETRY_DELAY_MS)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    return@any false
                }
            }
            allResolved
        }
        if (!endpointsResolved) {
            failStart(request, "AmneziaWG endpoint DNS resolution failed")
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return
        }
        val userspaceConfig = runCatching { parsed.toAwgUserspaceString() }.getOrElse { failure ->
            failStart(request, failure.message ?: "AmneziaWG configuration preparation failed")
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return
        }

        lastTunSetupError = null
        val builder = Builder().setSession(config.name).setBlocking(true)
        builder.setUnderlyingNetworks(arrayOf(selectedNetwork))
        awgInterface.addresses.filter { it.address is java.net.Inet4Address }.forEach { builder.addAddress(it.address, it.mask) }
        awgInterface.dnsServers.filterIsInstance<java.net.Inet4Address>().forEach(builder::addDnsServer)
        awgInterface.dnsSearchDomains.forEach(builder::addSearchDomain)
        var sawDefaultRoute = false
        parsed.peers.forEach { peer ->
            peer.allowedIps.filter { it.address is java.net.Inet4Address }.forEach { route ->
                if (route.mask == 0) sawDefaultRoute = true
                builder.addRoute(route.address, route.mask)
            }
        }
        if (!(sawDefaultRoute && parsed.peers.size == 1)) {
            builder.allowFamily(OsConstants.AF_INET)
        }
        builder.setMtu(awgInterface.mtu.orElse(1280))
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) builder.setMetered(false)
        if (!applyApplicationRouting(builder)) {
            failStart(request, lastTunSetupError ?: "AmneziaWG application routing failed")
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return
        }

        val established = try {
            socketBinding.withSelection { current ->
                if (current != awgSelection) null else builder.establish()
            }
        } catch (failure: Exception) {
            IDrugDiagnostics.error("AmneziaWG TUN establish failed", failure)
            null
        }
        if (established == null) {
            failStart(request, "Android could not establish the AmneziaWG VPN interface")
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return
        }
        if (!ownsLifecycleRequest(request)) {
            established.close()
            return
        }

        val tunnel = runCatching { AmneziaWgTunnel(this) }.getOrElse { failure ->
            established.close()
            failStart(request, failure.message ?: "AmneziaWG native library failed to load")
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return
        }
        amneziaWgTunnel = tunnel
        tunnel.endpointUpdates = {
            val resolved = AmneziaWgConfigSupport.resolveEndpoints(rawConfig) { host ->
                kotlinx.coroutines.runBlocking {
                    DnsCache.resolveAllAsync(host, timeoutMillis = 4_000, requireUnderlyingNetwork = true)
                }.firstOrNull() ?: error("AmneziaWG endpoint DNS resolution failed")
            }
            AmneziaWgConfigSupport.parseForEngine(resolved).toAwgUserspaceString()
                .lineSequence().filter { it.startsWith("public_key=") || it.startsWith("endpoint=") }
                .joinToString("\n", postfix = "\n") { line ->
                    if (line.startsWith("public_key=")) "$line\nupdate_only=true" else line
                }
        }
        retainContinuity(established)
        val started = runCatching {
            val detachedFd = established.detachFd()
            established.close()
            tunnel.start(
                interfaceName = "idrugawg",
                detachedTunFd = detachedFd,
                userspaceConfig = userspaceConfig,
                protectSocket = ::protectSocket
            )
        }
        if (started.isFailure || !tunnel.isReady) {
            val reason = started.exceptionOrNull()?.message ?: "AmneziaWG tunnel failed to start"
            failStart(request, reason)
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return
        }
        if (!ensureRuntimeMonitoring(request)) return
        val publishedConnected = updateLifecycleIfOwned(request) {
            lifecycleState = LifecycleState.CONNECTED
            lastError = null
            acknowledgedConnectionNonce = connectionNonce
        }
        if (!publishedConnected) return
        IDrugRuntimeProfiler.recordVpnConnected()
        showForegroundNotification(config.name, connected = true, request = request)
        notifyTunnelStateChanged()
        IDrugDiagnostics.mark("startVpn engine=amneziawg ready")
    }

    private fun stopVpnBlocking(
        request: Long,
        stopService: Boolean = true,
        stopServiceStartId: Int? = null,
        preserveError: Boolean = false,
        restartAfterCleanup: Boolean = false
    ) {
        if (!ownsLifecycleRequest(request)) return
        IDrugDiagnostics.warn("stopVpn requested stopping=$stopping core=$hasTunnelCore tunFd=${tunFd != null}")
        if (stopping) {
            deferUntilCleanup(request) {
                stopVpnBlocking(
                    request,
                    stopService,
                    stopServiceStartId,
                    preserveError,
                    restartAfterCleanup
                )
            }
            return
        }
        stopping = true
        processOwnership.cancelWait(processOwnerToken)
        pendingNetworkStart = null
        socketBinding.select(null)
        stopNetworkMonitoring()
        stopScreenStateMonitoring()
        stopPackageStateMonitoring()
        stopXrayPreferenceMonitoring()
        // Keep the fd protector installed until the core has stopped opening
        // sockets. finishStopVpn clears it after engine-owned cleanup.
        if (processOwnership.owns(processOwnerToken)) DnsCache.setUnderlyingNetwork(null)

        val hev = hevTunnel
        // A failed bounded join must not release the FD or start another reader.
        if (hev != null && runCatching(hev::stop).isFailure) {
            latePacketCleanup = {
                stopVpnBlocking(lifecycleRequest.get(), stopService, stopServiceStartId,
                    preserveError = true, restartAfterCleanup = restartAfterCleanup)
            }
            failStart(request, "Packet worker shutdown timed out; waiting for safe cleanup")
            return
        }
        hevTunnel = null
        val awg = amneziaWgTunnel
        amneziaWgTunnel = null
        val core = xrayCore
        xrayCore = null
        val fd = tunFd
        tunFd = null

        // The TUN consumer must release the descriptor before the loopback
        // SOCKS endpoint disappears, otherwise active HEV sessions can spin.
        awg?.let {
            runCatching(it::stop)
                .onFailure { failure -> IDrugDiagnostics.error("AmneziaWG stop failed", failure) }
        }
        if (core != null) {
            if (!stopXrayAndAwait(
                    request = request,
                    core = core,
                    fd = fd,
                    stopServiceOnLateCompletion = stopService,
                    stopServiceStartIdOnLateCompletion = stopServiceStartId,
                    preserveErrorOnLateCompletion = preserveError,
                    restartAfterCleanupOnLateCompletion = restartAfterCleanup,
                    timeoutMessage = "Xray tunnel shutdown timed out"
                )
            ) {
                return
            }
            IDrugDiagnostics.mark("stopVpn Xray stop complete")
        }
        // Engine stop helpers own fd; an empty service closes it directly.
        if (core == null) {
            fd?.close()
        }
        finishStopVpn(
            request = request,
            stopService = stopService,
            stopServiceStartId = stopServiceStartId,
            preserveError = preserveError,
            restartAfterCleanup = restartAfterCleanup
        )
    }

    /** Stops the TUN consumer before its loopback Xray proxy, then releases the shared fd. */
    private fun stopXrayAndAwait(
        request: Long,
        core: ProxyTunnelCore,
        fd: ParcelFileDescriptor?,
        stopServiceOnLateCompletion: Boolean,
        stopServiceStartIdOnLateCompletion: Int? = null,
        preserveErrorOnLateCompletion: Boolean,
        restartAfterCleanupOnLateCompletion: Boolean = false,
        timeoutMessage: String
    ): Boolean {
        stopping = true
        val latch = CountDownLatch(1)
        val timedOut = AtomicBoolean(false)
        val lateFinalizerQueued = AtomicBoolean(false)
        fun queueLateFinalizer() {
            if (!lateFinalizerQueued.compareAndSet(false, true)) return
            val finalize = Runnable {
                fd?.close()
                finishStopVpn(
                    request = request,
                    stopService = stopServiceOnLateCompletion,
                    stopServiceStartId = stopServiceStartIdOnLateCompletion,
                    preserveError = preserveErrorOnLateCompletion,
                    restartAfterCleanup = restartAfterCleanupOnLateCompletion
                )
            }
            if (lifecycleExecutor.isShutdown) {
                fd?.close()
            } else {
                runCatching { enqueueLifecycle(finalize) }
                    .onFailure {
                        fd?.close()
                    }
            }
        }

        val stopCompletion = Runnable {
            latch.countDown()
            if (timedOut.get()) queueLateFinalizer()
        }
        core.stop(stopCompletion)

        val stopped = try {
            latch.await(STACK_OPERATION_TIMEOUT_SECONDS, TimeUnit.SECONDS)
        } catch (failure: InterruptedException) {
            Thread.currentThread().interrupt()
            IDrugDiagnostics.error("Interrupted while waiting for Xray shutdown", failure)
            false
        }
        if (stopped) {
            fd?.close()
            return true
        }

        timedOut.set(true)
        if (latch.count == 0L) queueLateFinalizer()
        val ownsTimedOutState = updateLifecycleIfOwned(request) {
            lifecycleState = if (preserveErrorOnLateCompletion) {
                LifecycleState.ERROR
            } else {
                LifecycleState.STOPPING
            }
            if (lastError == null) lastError = timeoutMessage
        }
        IDrugDiagnostics.error(timeoutMessage)
        if (ownsTimedOutState) notifyTunnelStateChanged()
        return false
    }

    private fun finishStopVpn(
        request: Long,
        stopService: Boolean = true,
        stopServiceStartId: Int? = null,
        preserveError: Boolean = false,
        restartAfterCleanup: Boolean = false
    ) {
        IDrugDiagnostics.warn("finishStopVpn stopService=$stopService tunFd=${tunFd != null}")
        val finalization = synchronized(lifecycleStateLock) {
            val decision = VpnLifecyclePolicy.stopFinalization(
                completedRequest = request,
                latestRequest = lifecycleRequest.get(),
                stopServiceRequested = stopService
            )
            if (decision.ownsLatestRequest) {
                if (processOwnership.owns(processOwnerToken)) IDrugRuntimeProfiler.recordVpnStopped()
                val cleanupDisposition = VpnLifecyclePolicy.cleanupDisposition(
                    restartAfterCleanup = restartAfterCleanup,
                    preserveDiagnosticError = preserveError
                )
                stopNetworkMonitoring()
                stopScreenStateMonitoring()
                stopPackageStateMonitoring()
                stopXrayPreferenceMonitoring()
                if (processOwnership.owns(processOwnerToken)) {
                    SocketProtector.clearProtector()
                    DnsCache.setUnderlyingNetwork(null)
                    DnsCache.setActiveProxyDomain(null)
                    IDrugLogger.logSink = null
                }
                socketBinding.select(null)
                tunFd?.close()
                tunFd = null
                if (!restartAfterCleanup) {
                    if (!serviceDestroyed) clearRestartIntent()
                    continuityFd?.close()
                    continuityFd = null
                }
                hevTunnel = null
                xrayCore = null
                amneziaWgTunnel = null
                currentConfig = null
                activeProbeClient?.let { client ->
                    client.dispatcher.cancelAll()
                    client.connectionPool.evictAll()
                }
                activeProbeClient = null
                mainHandler.removeCallbacks(screenOffQuiesce)
                acknowledgedConnectionNonce = null
                allowedApplications = emptyList()
                disallowedApplications = emptyList()
                mainHandler.removeCallbacks(liveNotificationUpdater)
                lastNotificationRx = 0L
                lastNotificationTx = 0L
                lastNotificationSampleAt = 0L
                stopping = false
                if (cleanupDisposition.restartConnection) {
                    // A SWITCH fallback is one continuous connection request:
                    // never expose an intermediate IDLE state to tile/UI.
                    lifecycleState = LifecycleState.CONNECTING
                    if (cleanupDisposition.clearDiagnosticError) lastError = null
                } else {
                    if (cleanupDisposition.publishIdle) lifecycleState = LifecycleState.IDLE
                    if (cleanupDisposition.clearDiagnosticError) lastError = null
                    // A fast startup failure may reach terminal IDLE before
                    // the controller's first poll. Retain the accepted nonce
                    // with the diagnostic error until STOP/new START consumes
                    // it, so the failure is acknowledged without a 40s wait.
                    if (!preserveError) runtimeRequestedConnectionNonce = null
                }

                // Resource-only SWITCH cleanup retains the foreground lease;
                // native/TUN initialization must never run while demoted.
                if (cleanupDisposition.removeForeground) {
                    @Suppress("DEPRECATION")
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        stopForeground(STOP_FOREGROUND_REMOVE)
                    } else {
                        stopForeground(true)
                    }
                }
            }
            decision
        }
        if (!finalization.ownsLatestRequest) {
            stopping = false
            resumeAfterCleanup()
            IDrugDiagnostics.warn("finishStopVpn ignored stale request=$request")
            return
        }
        notifyTunnelStateChanged()
        if (finalization.stopService) {
            // Publish terminal IDLE (with a retained diagnostic error, if any)
            // before releasing the started-service owner. The request check on
            // the main thread prevents this finalizer from stopping a newer
            // START/SWITCH delivered after cleanup completed.
            mainHandler.post {
                synchronized(lifecycleStateLock) {
                    if (!ownsLifecycleRequest(request) ||
                        lifecycleState != LifecycleState.IDLE ||
                        hasTunnelCore || tunFd != null || stopping
                    ) return@synchronized
                    if (stopServiceStartId != null) {
                        // Fails safely if Android has already delivered a newer start ID.
                        stopSelfResult(stopServiceStartId)
                    } else {
                        stopSelf()
                    }
                }
            }
        }
        resumeAfterCleanup()
        if (serviceDestroyed && !hasTunnelCore && quarantinedTransition == null && latePacketCleanup == null) {
            networkEventThread.quitSafely()
            lifecycleExecutor.shutdown()
        }
        if (!restartAfterCleanup && !hasActiveResources && quarantinedTransition == null && latePacketCleanup == null) {
            processOwnership.release(processOwnerToken)
        }
    }

    private fun failStart(request: Long, message: String) {
        val publishedError = updateLifecycleIfOwned(request) {
            lifecycleState = LifecycleState.ERROR
            lastError = message
        }
        if (!publishedError) return
        logger.error("[VPN] $message")
        IDrugDiagnostics.error("startVpn failed: $message")
        notifyTunnelStateChanged()
    }

    fun refreshNotificationSettings() {
        val snapshot = synchronized(lifecycleStateLock) {
            val config = currentConfig
            if (lifecycleState == LifecycleState.CONNECTED && isRunning && config != null) {
                lifecycleRequest.get() to config.name
            } else {
                null
            }
        }
        snapshot?.let { (request, name) ->
            showForegroundNotification(name, connected = true, request = request)
        }
    }

    private fun ensureRuntimeMonitoring(request: Long): Boolean {
        if (!ownsLifecycleRequest(request)) return false
        startNetworkMonitoring()
        startScreenStateMonitoring()
        if (!startPackageStateMonitoring()) {
            failStart(
                request,
                "Android could not monitor selected applications for safe VPN routing."
            )
            stopVpnBlocking(request = request, stopService = true, preserveError = true)
            return false
        }
        return true
    }

    private fun showForegroundNotification(
        configName: String?,
        connected: Boolean,
        request: Long
    ) {
        mainHandler.post notification@{
            if (serviceDestroyed) return@notification
            synchronized(lifecycleStateLock) {
                val stateMatches = if (connected) {
                    lifecycleState == LifecycleState.CONNECTED && isRunning
                } else {
                    lifecycleState == LifecycleState.PREPARING ||
                        lifecycleState == LifecycleState.CONNECTING
                }
                if (!ownsLifecycleRequest(request) || !stateMatches) return@notification

                val verifiedConnected = connected
                val content = notificationContent(configName, verifiedConnected)
                publishForegroundNotification(content)
                mainHandler.removeCallbacks(liveNotificationUpdater)
                if (verifiedConnected && getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
                        .getBoolean("liveUsageChip", false) && isDeviceInteractive()
                ) {
                    // notificationContent already sampled traffic once.
                    mainHandler.postDelayed(liveNotificationUpdater, LIVE_NOTIFICATION_INTERVAL_MS)
                }
            }
        }
    }

    /**
     * Unconditional foreground promotion for a valid START/SWITCH command.
     * onStartCommand runs on the main thread, so doing this inline closes the
     * Android FGS deadline race. Generation checks remain appropriate only for
     * later cosmetic notification updates.
     */
    private fun promoteToForeground(configName: String?, connected: Boolean) {
        publishForegroundNotification(notificationContent(configName, connected))
    }

    private fun publishForegroundNotification(content: ConnectionNotificationContent) {
        notificationPublisher.publish(content, force = true) {
            val notification = buildNotification(content)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                startForeground(
                    NOTIFICATION_ID,
                    notification,
                    ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
                )
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        }
    }

    private fun notifyTunnelStateChanged() {
        if (liveInstance != null && liveInstance !== this) return
        sendBroadcast(
            Intent("pw.idrug.connections.action.REFRESH_TUNNEL_STATES")
                .setPackage(packageName)
        )
    }

    private fun notifyRuntimeSettingsApplied(
        scopes: Set<VpnRuntimeApplyScope>,
        success: Boolean
    ) {
        scopes.map(VpnRuntimeApplyScope::publicName).distinct().forEach { scope ->
            sendBroadcast(
                Intent(ACTION_RUNTIME_SETTINGS_APPLIED)
                    .setPackage(packageName)
                    .putExtra(EXTRA_RUNTIME_APPLY_SCOPE, scope)
                    .putExtra(EXTRA_RUNTIME_APPLY_SUCCESS, success)
            )
        }
    }

    private fun buildTunInterface(): ParcelFileDescriptor? {
        lastTunSetupError = null
        IDrugDiagnostics.mark("buildTun begin allowed=${allowedApplications.size} disallowed=${disallowedApplications.size}")
        val prefs = getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
        val builder = Builder()
            // TUN IP
            .addAddress("192.0.2.2", 32)
            // MTU
            .setMtu(BuildConfig.TUNNEL_MTU)
            // HEV performs asynchronous packet I/O on the descriptor.
            .setBlocking(false)

        // Inherit the physical network's meteredness, just like the AWG path.
        // Otherwise modern Android treats this VPN as metered even on Wi-Fi
        // and can suspend background traffic for apps restricted on mobile data.
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) builder.setMetered(false)

        selectedDnsServers(prefs.getString("dnsProvider", "cloudflare"))
            .forEach(builder::addDnsServer)

        if (!applyApplicationRouting(builder)) return null

        // Apply IPv4 bypass (exclude private/local ranges) via split routing.
        // Android has no addExcludedRoute API, so we replace the catch-all 0.0.0.0/0
        // with the complement routes that cover all public IP space. This allows
        // LAN devices (printers, NAS, local servers) to be reachable without
        // going through the VPN tunnel.
        //
        // The route list below covers 0.0.0.0/0 minus:
        //   10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16
        // (standard private / CGNAT / loopback ranges from BYPASS_IPV4_ROUTES).
        for (route in TunnelRoutePolicy.tunneledIpv4Routes) {
            builder.addRoute(route.address, route.prefixLength)
        }

        // Session name for system UI
        builder.setSession("iDrug Connections")

        return try {
            socketBinding.withSelection { selected ->
                // A null selection must preserve Android's default underlying
                // network. Passing emptyArray() explicitly disables all
                // underlying connectivity for the VPN.
                selected.network?.let { builder.setUnderlyingNetworks(arrayOf(it)) }
                // Android blocks IPv6 for included UIDs when no IPv6 configuration is supplied.
                builder.establish().also {
                    IDrugDiagnostics.mark("buildTun establish returned=${it != null} networkGeneration=${selected.generation}")
                }
            }
        } catch (e: Exception) {
            logger.error("[VPN] Failed to set tunnel settings: ${e.message ?: e}")
            IDrugDiagnostics.error("buildTun establish exception", e)
            null
        }
    }

    /**
     * Applies Android UID routing before the TUN is established.
     *
     * This is deliberately fail-closed. A missing package is harmless because
     * it has no UID or traffic, but every other failure aborts TUN creation.
     * Continuing after a failed exclusion would silently route that app through
     * the VPN, which violates the user's explicit bypass selection.
     */
    private fun applyApplicationRouting(builder: Builder): Boolean {
        val allowed = allowedApplications.filter { it.isNotBlank() }.distinct()
        // AWG has no loopback proxy: its health request must use the actual VPN Network.
        // Transport/DNS sockets are explicitly protected/bound to the physical network.
        val includeProbeUid = currentConfig?.outboundProtocol == OutboundProtocol.AMNEZIA_WG
        val disallowed = (disallowedApplications + if (includeProbeUid) emptyList() else listOf(packageName))
            .filter { it.isNotBlank() && (!includeProbeUid || it != packageName) }.distinct()

        if (allowed.isNotEmpty()) {
            var applied = 0
            for (targetPackage in allowed) {
                try {
                    builder.addAllowedApplication(targetPackage)
                    applied++
                } catch (_: PackageManager.NameNotFoundException) {
                    logger.info("[VPN] Allowed app is no longer installed: $targetPackage")
                } catch (failure: Exception) {
                    return applicationRoutingFailure("include", targetPackage, failure)
                }
            }
            if (applied == 0) {
                lastTunSetupError =
                    "None of the selected VPN applications are currently installed."
                logger.error("[VPN] Per-app routing refused an empty effective allow-list")
                IDrugDiagnostics.error("app routing empty effective allow-list")
                return false
            }
            if (includeProbeUid && packageName !in allowed) builder.addAllowedApplication(packageName)
            logger.info("[VPN] Per-app routing: include $applied/${allowed.size} apps")
            return true
        } else if (disallowed.isNotEmpty()) {
            var applied = 0
            for (targetPackage in disallowed) {
                try {
                    builder.addDisallowedApplication(targetPackage)
                    applied++
                } catch (_: PackageManager.NameNotFoundException) {
                    logger.info("[VPN] Excluded app is no longer installed: $targetPackage")
                } catch (failure: Exception) {
                    return applicationRoutingFailure("exclude", targetPackage, failure)
                }
            }
            logger.info("[VPN] Per-app routing: exclude $applied/${disallowed.size} apps")
        }
        return true
    }

    private fun applicationRoutingFailure(
        operation: String,
        targetPackage: String,
        failure: Exception
    ): Boolean {
        lastTunSetupError =
            "Android could not safely $operation $targetPackage from the VPN routing policy."
        logger.error(
            "[VPN] Per-app routing failed ($operation $targetPackage): " +
                (failure.message ?: failure)
        )
        IDrugDiagnostics.error("app routing $operation failed for $targetPackage", failure)
        return false
    }

    private fun quiescePacketPath() {
        hevTunnel?.stop()
    }

    /** A new TUN fd discards queued old-generation packets before a fresh HEV starts. */
    private fun reapplyTunnelSettings(config: ProxyConfiguration): Boolean {
        IDrugDiagnostics.warn("reapplyTunnelSettings begin")
        val core = xrayCore ?: return false
        val oldHev = hevTunnel ?: return false
        val oldFd = tunFd ?: return false
        if (!core.isReady) return false

        runCatching(oldHev::stop).onFailure {
            IDrugDiagnostics.error("reapplyTunnelSettings HEV stop failed", it)
            return false
        }
        val newFd = buildTunInterface()
        if (newFd != null) {
            retainContinuity(newFd)
            val newHev = newHevTunnel()
            return runCatching {
                newHev.start(
                    tunFd = newFd.fd,
                    socksPort = core.localProxyPort(),
                    credentials = core.localCredentials,
                    mtu = BuildConfig.TUNNEL_MTU,
                    ipv6Enabled = false,
                    icmpReplyEnabled = currentPreferences().getBoolean(
                        SystemTrafficRule.ICMP_BYPASS.preferenceKey,
                        SystemTrafficRule.ICMP_BYPASS.defaultEnabled
                    )
                )
                tunFd = newFd
                hevTunnel = newHev
                oldFd.close()
                logger.info("[VPN] Tunnel settings reapplied without restarting Xray")
                IDrugDiagnostics.mark("reapplyTunnelSettings ok")
                true
            }.getOrElse { failure ->
                newFd.close()
                IDrugDiagnostics.error("reapplyTunnelSettings HEV start failed", failure)
                false
            }
        } else {
            logger.error("[VPN] Failed to reapply tunnel settings")
            IDrugDiagnostics.error("reapplyTunnelSettings failed")
            return false
        }
    }

    /** Restarts only HEV when its packet policy changes; the TUN fd stays owned. */
    private fun reapplyHevSettings(allowStopped: Boolean = false): Boolean {
        val core = xrayCore ?: return false
        val oldHev = hevTunnel ?: return false
        val fd = tunFd ?: return false
        if (!core.isReady || (!allowStopped && !oldHev.isReady)) return false
        val prefs = currentPreferences()
        runCatching(oldHev::stop).onFailure {
            IDrugDiagnostics.error("reapplyHevSettings stop failed", it)
            return false
        }
        val replacement = newHevTunnel()
        return runCatching {
            replacement.start(
                tunFd = fd.fd,
                socksPort = core.localProxyPort(),
                credentials = core.localCredentials,
                mtu = BuildConfig.TUNNEL_MTU,
                ipv6Enabled = false,
                icmpReplyEnabled = prefs.getBoolean(
                    SystemTrafficRule.ICMP_BYPASS.preferenceKey,
                    SystemTrafficRule.ICMP_BYPASS.defaultEnabled
                )
            )
            hevTunnel = replacement
            IDrugDiagnostics.mark("reapplyHevSettings ok")
            true
        }.getOrElse { failure ->
            IDrugDiagnostics.error("reapplyHevSettings start failed", failure)
            runCatching {
                oldHev.start(
                    tunFd = fd.fd,
                    socksPort = core.localProxyPort(),
                    credentials = core.localCredentials,
                    mtu = BuildConfig.TUNNEL_MTU,
                    ipv6Enabled = false,
                    icmpReplyEnabled = prefs.getBoolean(
                        SystemTrafficRule.ICMP_BYPASS.preferenceKey,
                        SystemTrafficRule.ICMP_BYPASS.defaultEnabled
                    )
                )
                hevTunnel = oldHev
            }.onFailure { IDrugDiagnostics.error("reapplyHevSettings rollback failed", it) }
            false
        }
    }

    /**
     * Protects a socket from VPN routing (prevents loop-back through TUN).
     * Must be called for all outbound sockets used by protocol connections.
     */
    fun protectSocket(fd: Int): Boolean {
        if (fd < 0) return false
        // VpnService.protect(fd) is the contract required by libXray: keep the
        // core's outbound sockets out of our own TUN. An explicit physical
        // network bind is useful for stable handover selection, but it is only
        // best-effort. libXray treats a false ProtectFd result as a fatal dial
        // error, so an OEM android_setsocknetwork() rejection must not turn a
        // successfully protected socket into a black hole.
        val selected = socketBinding.snapshot()
        val protected = runCatching {
            socketBinding.protectAndBind(fd, selected, allowBindFailure = true)
        }.getOrDefault(false)
        if (!protected) {
            if (lastSocketProtectionFailure.getAndSet(selected.generation) != selected.generation) {
                IDrugDiagnostics.warn("Xray socket protection rejected networkGeneration=${selected.generation}")
            }
            return false
        }
        return true
    }

    private fun socketBindingGenerationForLog(): Long = socketBinding.snapshot().generation

    /** Rank current physical paths identically at startup and after callbacks. */
    private fun findUnderlyingNetwork(): Network? {
        val cm = getSystemService(ConnectivityManager::class.java) ?: return null
        // A partially populated callback cache must not select a lower-ranked
        // default on every rebuild and then rediscover the preferred path.
        val candidates = cm.allNetworks
            .mapNotNull { network ->
                val capabilities = cm.getNetworkCapabilities(network)
                    ?: return@mapNotNull null
                if (!capabilities.isUsableUnderlyingNetwork()) return@mapNotNull null
                val path = capabilities.toUnderlyingNetworkFingerprint()
                if (!path.notSuspended) return@mapNotNull null
                network to underlyingNetworkScore(path)
            }
        return selectRankedNetwork(candidates, socketBinding.snapshot().network, cm.activeNetwork)
    }

    private fun NetworkCapabilities.isUsableUnderlyingNetwork(): Boolean =
        !hasTransport(NetworkCapabilities.TRANSPORT_VPN) &&
            hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)

    private fun NetworkCapabilities.toUnderlyingNetworkFingerprint() =
        NetworkCapabilityFingerprint(
            transports = transportBitmask(this),
            validated = hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED),
            // The signal was added in API 28; older releases must not rank every
            // usable network as suspended merely because they cannot report it.
            notSuspended = Build.VERSION.SDK_INT < Build.VERSION_CODES.P ||
                hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_SUSPENDED),
            notMetered = hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED),
            captivePortal = hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL)
        )

    private fun underlyingNetworkScore(fingerprint: NetworkCapabilityFingerprint): Int {
        var score = 0
        if (fingerprint.validated) score += 100
        if (fingerprint.notSuspended) score += 40
        if (fingerprint.notMetered) score += 5
        score += when {
            fingerprint.transports and 0x4 != 0 -> 30
            fingerprint.transports and 0x1 != 0 -> 20
            fingerprint.transports and 0x2 != 0 -> 10
            else -> 0
        }
        return score
    }

    /**
     * Begins observing the system's underlying (non-VPN) network so we can
     * detect interface switches (Wi-Fi ↔ Cellular) and trigger a stack restart.
     */
    private fun startNetworkMonitoring() {
        if (networkCallback != null) return
        val cm = getSystemService(ConnectivityManager::class.java) ?: return

        lastUnderlyingNetwork = socketBinding.snapshot().network
        lastUnderlyingTransports = lastUnderlyingNetwork?.let(cm::getNetworkCapabilities)
            ?.let(::transportBitmask) ?: 0
        lastNetworkAvailable = lastUnderlyingNetwork != null
        hasObservedUnderlyingNetwork = lastNetworkAvailable
        publishPhysicalPathAvailability(lastNetworkAvailable)
        lastUnderlyingNetwork?.let { network ->
            cm.getLinkProperties(network)?.let { lp ->
                synchronized(networkCapabilityFingerprints) {
                    networkLinkFingerprints[network] = lp.fingerprint()
                }
            }
        }

        val request = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .removeTransportType(NetworkCapabilities.TRANSPORT_VPN)
            .build()

        val callback = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network): Unit = synchronized(networkCapabilityFingerprints) {
                if (networkCallback !== this) return
                IDrugRuntimeProfiler.recordNetworkCallback(IDrugRuntimeProfiler.NetworkCallbackType.AVAILABLE)
                IDrugDiagnostics.mark("network onAvailable network=$network")
                scheduleNetworkPathRefresh()
            }

            override fun onLost(network: Network): Unit = synchronized(networkCapabilityFingerprints) {
                if (networkCallback !== this) return
                IDrugRuntimeProfiler.recordNetworkCallback(IDrugRuntimeProfiler.NetworkCallbackType.LOST)
                if (network == socketBinding.snapshot().network) xrayCore?.physicalNetworkAvailable(false)
                socketBinding.lost(network)
                networkInterruptions.forget(network)
                synchronized(networkCapabilityFingerprints) {
                    networkCapabilityFingerprints.remove(network)
                    networkLinkFingerprints.remove(network)
                }
                IDrugDiagnostics.warn("network onLost network=$network")
                scheduleNetworkPathRefresh()
            }

            override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities): Unit = synchronized(networkCapabilityFingerprints) {
                if (networkCallback !== this) return
                IDrugRuntimeProfiler.recordNetworkCallback(IDrugRuntimeProfiler.NetworkCallbackType.CAPABILITIES)
                val selected = socketBinding.snapshot().network
                if (!caps.isUsableUnderlyingNetwork()) {
                    if (network == selected) {
                        // A short INTERNET-capability loss can recover before
                        // the debounced refresh sees it. Keep that edge so the
                        // native health gate is reopened on the same Network.
                        networkInterruptions.mark(network)
                        // A later identical usable fingerprint still needs to
                        // schedule refresh if the unavailable one was handled.
                        networkCapabilityFingerprints.remove(network)
                        xrayCore?.physicalNetworkAvailable(false)
                        scheduleNetworkPathRefresh()
                    }
                    return
                }
                val fingerprint = caps.toUnderlyingNetworkFingerprint()
                if (network == selected && !fingerprint.notSuspended)
                    xrayCore?.physicalNetworkAvailable(false)
                // Keep the interruption edge even if resume arrives inside the
                // debounce window. The Network ID need not change on LTE loss.
                networkInterruptions.observe(
                    network, selected, fingerprint.notSuspended
                )
                val previous = networkCapabilityFingerprints.put(network, fingerprint)
                networkInterruptions.observeValidation(network, selected,
                    previous?.validated, fingerprint.validated)
                // Android frequently reports bandwidth-only capability updates.
                // They do not change the socket path and must not trigger a
                // complete network scan or a tunnel restart.
                if (previous == fingerprint) return
                // Portal login can complete without a new Network or tunnel.
                // Wake the passive monitor on this edge even if validation is unchanged.
                if (network == selected && (previous?.captivePortal == true) != fingerprint.captivePortal) {
                    reconcileNativeProbes()
                    notifyTunnelStateChanged()
                }
                IDrugDiagnostics.mark(
                    "network capabilities changed network=$network " +
                        "transports=${transportSummary(fingerprint.transports)} " +
                        "validated=${fingerprint.validated} suspended=${!fingerprint.notSuspended}"
                )
                scheduleNetworkPathRefresh()
            }

            override fun onLinkPropertiesChanged(network: Network, lp: LinkProperties): Unit = synchronized(networkCapabilityFingerprints) {
                if (networkCallback !== this) return
                IDrugRuntimeProfiler.recordNetworkCallback(IDrugRuntimeProfiler.NetworkCallbackType.LINK_PROPERTIES)
                val fingerprint = lp.fingerprint()
                val previous = networkLinkFingerprints.put(network, fingerprint)
                if (previous == fingerprint) return
                // Underlying interface DNS / route may have changed; refresh DnsCache
                // so subsequent resolutions go through the new interface.
                if (network == socketBinding.snapshot().network) {
                    DnsCache.invalidateUnderlyingNetwork(network)
                    if (previous != null && fingerprint.requiresRecoveryFrom(previous)) {
                        networkInterruptions.mark(network)
                        scheduleNetworkPathRefresh()
                    }
                }
            }
        }

        try {
            synchronized(networkCapabilityFingerprints) {
                networkCallback = callback
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    cm.registerNetworkCallback(request, callback, networkHandler)
                } else {
                    cm.registerNetworkCallback(request, callback)
                }
            }
            IDrugRuntimeProfiler.recordNetworkCallbackRegistered()
            IDrugDiagnostics.mark("network monitoring registered")
        } catch (e: SecurityException) {
            synchronized(networkCapabilityFingerprints) {
                if (networkCallback === callback) networkCallback = null
            }
            logger.debug("[VPN] Failed to register network callback: ${e.message}")
            IDrugDiagnostics.error("network monitoring register failed", e)
        }
    }

    private fun LinkProperties.fingerprint() = NetworkLinkFingerprint(
        interfaceName = interfaceName,
        addresses = linkAddresses.map { "${it.address.hostAddress}/${it.prefixLength}" }.toSet(),
        routes = routes.map { route ->
            // RouteInfo.getType is public only since API33. Older devices still
            // track destination/gateway/interface changes without invoking it.
            val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) route.type.toString() else "legacy"
            "${route.destination}|${route.gateway?.hostAddress}|${route.`interface`}|$type"
        }.toSet(),
        dnsServers = dnsServers.mapNotNull { it.hostAddress }.sorted(),
        searchDomains = domains,
        privateDnsActive = Build.VERSION.SDK_INT >= Build.VERSION_CODES.P && isPrivateDnsActive,
        privateDnsServerName = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) privateDnsServerName else null
    )

    private fun handleBestPathUpdate() {
        if (lifecycleExecutor.isShutdown) return
        enqueueLifecycle {
            if (stopping || serviceDestroyed) return@enqueueLifecycle
            val pending = pendingNetworkStart
            if (pending != null) {
                if (!ownsLifecycleRequest(pending.request)) { pendingNetworkStart = null; return@enqueueLifecycle }
                if (findUnderlyingNetwork() != null) {
                    pendingNetworkStart = null
                    stopNetworkMonitoring()
                    startVpnBlocking(pending.config, pending.request, pending.nonce)
                }
                return@enqueueLifecycle
            }
            if (!hasTunnelCore) return@enqueueLifecycle
            val best = findUnderlyingNetwork()
            handlePathUpdate(best, available = best != null)
        }
    }

    private fun scheduleNetworkPathRefresh() {
        networkHandler.removeCallbacks(networkPathRefresh)
        networkHandler.postDelayed(networkPathRefresh, NETWORK_PATH_DEBOUNCE_MS)
    }

    private fun stopNetworkMonitoring() {
        cancelNetworkRecoveryRetry()
        physicalPathAvailable = null
        recoveringPhysicalPath = false
        val callback = synchronized(networkCapabilityFingerprints) {
            val registered = networkCallback ?: return
            // Retired callbacks must not invalidate a successor's socket selection.
            networkCallback = null
            networkHandler.removeCallbacks(networkPathRefresh)
            networkCapabilityFingerprints.clear()
            networkLinkFingerprints.clear()
            networkInterruptions.clear()
            registered
        }
        lastUnderlyingNetwork = null
        lastUnderlyingTransports = 0
        lastNetworkAvailable = false
        hasObservedUnderlyingNetwork = false
        IDrugRuntimeProfiler.recordNetworkCallbackUnregistered()
        try {
            getSystemService(ConnectivityManager::class.java)?.unregisterNetworkCallback(callback)
            IDrugDiagnostics.mark("network monitoring unregistered")
        } catch (_: IllegalArgumentException) {
            // Already unregistered
        }
    }

    /** Pauses cosmetic sampling while the display is off. */
    private fun startScreenStateMonitoring() {
        if (screenStateReceiver != null) return
        val powerManager = getSystemService(PowerManager::class.java)
        val idleTransition = DeviceIdleTransition(
            powerManager?.isDeviceIdleMode == true, powerManager.inLightIdle()
        ) { pauseNativeProbes() }
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                when (intent.action) {
                    PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED,
                    PowerManager.ACTION_DEVICE_LIGHT_IDLE_MODE_CHANGED -> {
                        if (idleTransition.update(powerManager?.isDeviceIdleMode == true, powerManager.inLightIdle())) {
                            reconcileNativeProbes()
                            val request = lifecycleRequest.get()
                            val core = xrayCore
                            enqueueLifecycle {
                                if (ownsLifecycleRequest(request) && !serviceDestroyed &&
                                    core != null && xrayCore === core && core.isReady) {
                                    core.retireIdleTransports()
                                }
                            }
                            // Network may become usable during a maintenance window
                            // with the screen still off. Refresh events, never poll.
                            networkHandler.removeCallbacks(networkPathRefresh)
                            networkHandler.post(networkPathRefresh)
                        }
                    }
                    Intent.ACTION_SCREEN_OFF -> {
                        sleepTimestampMillis = SystemClock.elapsedRealtime()
                        // A live speed chip is not visible with the display off.
                        // Stop its five-second notification wakeups until wake.
                        mainHandler.removeCallbacks(liveNotificationUpdater)
                        mainHandler.removeCallbacks(screenOffQuiesce)
                        mainHandler.postDelayed(screenOffQuiesce, SCREEN_OFF_QUIESCE_DELAY_MS)
                    }
                    Intent.ACTION_SCREEN_ON -> {
                        mainHandler.removeCallbacks(screenOffQuiesce)
                        val sleepSecs = if (sleepTimestampMillis == 0L) 0L else
                            (SystemClock.elapsedRealtime() - sleepTimestampMillis) / 1000L
                        // SCREEN_ON is the single authoritative wake edge.
                        // Connectivity callbacks still cover a real path
                        // change that happens between screen-on and unlock.
                        sleepTimestampMillis = 0L
                        reconcileNativeProbes()
                        if (sleepSecs >= 60L) {
                            val request = lifecycleRequest.get()
                            val core = xrayCore
                            enqueueLifecycle {
                                if (ownsLifecycleRequest(request) && !serviceDestroyed &&
                                    core != null && xrayCore === core && core.isReady) {
                                    core.retireIdleTransports()
                                }
                            }
                        }
                        val runningAtWake = isRunning
                        val liveUsageChipEnabled = runningAtWake && currentConfig != null &&
                            getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
                                .getBoolean("liveUsageChip", false)
                        val trafficAtWake = if (liveUsageChipEnabled) {
                            getStats()
                        } else {
                            null
                        }
                        resumeLiveNotificationUpdates(
                            traffic = trafficAtWake,
                            enabled = liveUsageChipEnabled
                        )
                        refreshNetworkPathAfterWake(
                            sleepSeconds = sleepSecs,
                            event = "screen-on"
                        )
                    }
                }
            }
        }
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                addAction(PowerManager.ACTION_DEVICE_LIGHT_IDLE_MODE_CHANGED)
            }
        }
        try {
            registerReceiver(receiver, filter)
            screenStateReceiver = receiver
        } catch (e: Throwable) {
            logger.debug("[VPN] Screen state receiver register failed: ${e.message}")
        }
    }

    private fun refreshNetworkPathAfterWake(
        sleepSeconds: Long,
        event: String
    ) {
        logger.debug("[VPN] Device wake event=$event after ${sleepSeconds}s")
        if ((!hasTunnelCore && pendingNetworkStart == null) ||
            (sleepSeconds < WAKE_PATH_REFRESH_MIN_SLEEP_SECONDS && lifecycleState != LifecycleState.ERROR)) {
            return
        }
        // Compare the physical Network/capabilities with the recorded baseline.
        // A healthy unchanged path remains intact.
        networkHandler.removeCallbacks(networkPathRefresh)
        networkHandler.post(networkPathRefresh)
        IDrugDiagnostics.mark("wake path refresh event=$event sleepSeconds=$sleepSeconds")
    }

    private fun stopScreenStateMonitoring() {
        mainHandler.removeCallbacks(screenOffQuiesce)
        val r = screenStateReceiver ?: return
        screenStateReceiver = null
        sleepTimestampMillis = 0L
        try { unregisterReceiver(r) } catch (_: Throwable) {}
    }

    /**
     * VpnService.Builder resolves package names to UIDs at establish time.
     * Rebuild the TUN policy when a selected package is installed/replaced so
     * an exclusion cannot keep pointing at a stale UID.
     */
    private fun startPackageStateMonitoring(): Boolean {
        if (packageStateReceiver != null) return true
        if (allowedApplications.isEmpty() && disallowedApplications.isEmpty()) return true
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context, intent: Intent) {
                val changedPackage = intent.data?.schemeSpecificPart ?: return
                if (
                    changedPackage !in allowedApplications &&
                    changedPackage !in disallowedApplications
                ) return
                logger.info("[VPN] Selected app package changed: $changedPackage")
                mainHandler.removeCallbacks(packageRoutingRefresh)
                mainHandler.postDelayed(packageRoutingRefresh, PACKAGE_POLICY_REFRESH_DELAY_MS)
            }
        }
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_PACKAGE_ADDED)
            addAction(Intent.ACTION_PACKAGE_REMOVED)
            addAction(Intent.ACTION_PACKAGE_REPLACED)
            addDataScheme("package")
        }
        try {
            ContextCompat.registerReceiver(
                this,
                receiver,
                filter,
                // This receiver reacts only to framework package broadcasts.
                // Do not let another application spoof one and force a TUN
                // rebuild or a VPN disconnect.
                ContextCompat.RECEIVER_NOT_EXPORTED
            )
            packageStateReceiver = receiver
            return true
        } catch (failure: Throwable) {
            logger.error("[VPN] Package monitor registration failed: ${failure.message ?: failure}")
            IDrugDiagnostics.error("package monitor registration failed", failure)
            return false
        }
    }

    private fun stopPackageStateMonitoring() {
        mainHandler.removeCallbacks(packageRoutingRefresh)
        val receiver = packageStateReceiver ?: return
        packageStateReceiver = null
        try {
            unregisterReceiver(receiver)
        } catch (_: Throwable) {
            // Already unregistered by process/service teardown.
        }
    }

    private fun isDeviceInteractive(): Boolean =
        getSystemService(PowerManager::class.java)?.isInteractive != false

    private fun resumeLiveNotificationUpdates(
        traffic: Pair<Long, Long>?,
        enabled: Boolean
    ) {
        if (!enabled || !isRunning || currentConfig == null) return
        val sample = traffic ?: return
        lastNotificationRx = sample.first
        lastNotificationTx = sample.second
        lastNotificationSampleAt = SystemClock.elapsedRealtime()
        mainHandler.removeCallbacks(liveNotificationUpdater)
        mainHandler.postDelayed(liveNotificationUpdater, LIVE_NOTIFICATION_INTERVAL_MS)
    }

    /**
     * Decides whether a network update represents a meaningful change that
     * requires recovering the transport. Compares the current snapshot to the
     * previous one and triggers recovery only when the underlying interface
     * (or its transport set) actually changed, or when connectivity is restored
     * after being lost.
     */
    private fun handlePathUpdate(network: Network?, available: Boolean, caps: NetworkCapabilities? = null) {
        val cm = getSystemService(ConnectivityManager::class.java) ?: return

        if (!available || network == null) {
            publishPhysicalPathAvailability(false)
            xrayCore?.physicalNetworkAvailable(false)
            if (lastNetworkAvailable) {
                IDrugRuntimeProfiler.recordMeaningfulNetworkChange()
                logger.warning("[VPN] Network path unavailable; active connections interrupted")
                IDrugDiagnostics.warn("handlePathUpdate unavailable; awaiting a usable path")
                lastNetworkAvailable = false
                lastUnderlyingNetwork = null
                lastUnderlyingTransports = 0
                socketBinding.select(null)
                DnsCache.setUnderlyingNetwork(null)
            }
            return
        }

        val networkCaps = caps ?: cm.getNetworkCapabilities(network)
        if (
            networkCaps == null ||
            networkCaps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ||
            !networkCaps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
        ) {
            publishPhysicalPathAvailability(false)
            return
        }

        val notSuspended = networkCaps.toUnderlyingNetworkFingerprint().notSuspended
        if (!notSuspended) {
            publishPhysicalPathAvailability(false)
            xrayCore?.physicalNetworkAvailable(false)
            return
        }
        publishPhysicalPathAvailability(true)
        val resumedAfterSuspension = networkInterruptions.needsRecovery(network, notSuspended)

        val transports = transportBitmask(networkCaps)
        val previousNetwork = lastUnderlyingNetwork
        val previousTransports = lastUnderlyingTransports
        val wasAvailable = lastNetworkAvailable
        val hadObservedNetwork = hasObservedUnderlyingNetwork
        if (!hadObservedNetwork && amneziaWgTunnel != null) {
            lastUnderlyingNetwork = network
            lastUnderlyingTransports = transports
            lastNetworkAvailable = true
            hasObservedUnderlyingNetwork = true
            DnsCache.setUnderlyingNetwork(network)
            runCatching { setUnderlyingNetworks(arrayOf(network)) }
            return
        }
        if (!wasAvailable || previousNetwork != network || previousTransports != transports ||
            socketBinding.snapshot().network != network || resumedAfterSuspension
        ) {
            IDrugRuntimeProfiler.recordMeaningfulNetworkChange()
            // Keep the old advertisement and binding together until its HEV
            // and Xray generation stops. Startup selects/publishes the latest
            // physical path; callbacks never redirect an old core's sockets.
            notifyEnginePathChanged(network,
                if (resumedAfterSuspension) "physical path recovered or link properties changed"
                else "network interface change"
            )
            return
        }

    }

    private fun notifyEnginePathChanged(network: Network, summary: String) {
        val config = currentConfig ?: return
        val nonce = acknowledgedConnectionNonce ?: return
        val request = lifecycleRequest.get()
        if (!ownsLifecycleRequest(request) || stopping) return
        val core = xrayCore
        val awg = amneziaWgTunnel
        if (core == null && awg == null) return
        core?.physicalNetworkAvailable(false)
        val revision = networkInterruptions.revision(network)
        val completion = nativeTransitionCompletion()
        updateLifecycleIfOwned(request) {
            recoveringPhysicalPath = true
            lifecycleState = LifecycleState.CONNECTING
        }
        showForegroundNotification(config.name, false, request)
        notifyTunnelStateChanged()
        IDrugDiagnostics.mark("engine network recovery begin reason=$summary tunRetained=true")

        val prepare = {
            completion.requireCurrent(ownsLifecycleRequest(request))
            val cm = getSystemService(ConnectivityManager::class.java)
            val caps = cm?.getNetworkCapabilities(network)
            check(caps?.isUsableUnderlyingNetwork() == true &&
                caps.toUnderlyingNetworkFingerprint().notSuspended) { "Physical network is unavailable" }
            check(socketBinding.select(network)) { "Physical network selection failed" }
            DnsCache.setUnderlyingNetwork(network)
            DnsCache.invalidateUnderlyingNetwork(network)
            reconcileNativeProbes(core, preparingPath = true)
            Unit
        }
        if (awg != null) {
            awg.recoverNetwork(prepare, { completion.finish() }, { completion.finish(it) })
        } else {
            core!!.recoverNetwork(prepare, { completion.finish() }, { completion.finish(it) })
        }
        if (!awaitPacketTransition(completion, request) || !ownsLifecycleRequest(request)) return
        if (completion.failure != null) {
            updateLifecycleIfOwned(request) { recoveringPhysicalPath = false }
            lastNetworkAvailable = false
            IDrugDiagnostics.error("engine network recovery failed", completion.failure)
            failStart(request, completion.failure?.message ?: "Network recovery failed")
            scheduleNetworkRecoveryRetry(network, request, revision)
            return
        }
        val currentCaps = getSystemService(ConnectivityManager::class.java)?.getNetworkCapabilities(network)
        if (socketBinding.snapshot().network != network || currentCaps?.isUsableUnderlyingNetwork() != true ||
            !currentCaps.toUnderlyingNetworkFingerprint().notSuspended) {
            // A second handover may race native startup. Its callbacks still
            // own the next refresh; never publish the retired path as ready.
            lastNetworkAvailable = false
            updateLifecycleIfOwned(request) { recoveringPhysicalPath = false }
            scheduleNetworkPathRefresh()
            return
        }
        // Xray restarted its SOCKS listeners. On a physical handover the old TUN
        // still contains streams bound to the retired listeners. Replace it so
        // clients receive a new Android Network and establish fresh connections.
        val replaceTun = core != null &&
            lastUnderlyingNetwork != network
        if (replaceTun && !reapplyTunnelSettings(config)) {
            lastNetworkAvailable = false
            updateLifecycleIfOwned(request) { recoveringPhysicalPath = false }
            failStart(request, "Failed to re-establish the VPN interface after network change")
            scheduleNetworkRecoveryRetry(network, request, revision)
            return
        }
        lastUnderlyingNetwork = network
        lastUnderlyingTransports = transportBitmask(currentCaps)
        lastNetworkAvailable = true
        hasObservedUnderlyingNetwork = true
        networkInterruptions.acknowledge(network, revision)
        cancelNetworkRecoveryRetry()
        val connected = updateLifecycleIfOwned(request) {
            recoveringPhysicalPath = false
            lifecycleState = LifecycleState.CONNECTED
            lastError = null
            acknowledgedConnectionNonce = nonce
        }
        if (!connected) return
        reconcileNativeProbes()
        showForegroundNotification(config.name, true, request)
        notifyTunnelStateChanged()
        IDrugDiagnostics.mark("engine network recovery complete tunRetained=${!replaceTun}")
    }

    private fun cancelNetworkRecoveryRetry() = synchronized(lifecycleStateLock) {
        pendingNetworkRecoveryRetry?.let(mainHandler::removeCallbacks)
        pendingNetworkRecoveryRetry = null
        networkRecoveryRetryBudget.reset()
    }

    /** Called by the lifecycle worker, outside the network-callback map lock. */
    private fun publishPhysicalPathAvailability(available: Boolean) {
        val changed = synchronized(lifecycleStateLock) {
            (physicalPathAvailable != available).also { physicalPathAvailable = available }
        }
        if (changed) notifyTunnelStateChanged()
    }

    internal fun recoverySnapshot(): ConnectionRecoverySnapshot = synchronized(lifecycleStateLock) {
        val owned = hasActiveResources
        ConnectionRecoverySnapshot(
            stage = connectionRecoveryStage(
                stopping = stopping || lifecycleState == LifecycleState.STOPPING,
                ownsResources = owned,
                physicalPathAvailable = physicalPathAvailable,
                checkingReserve = false,
                waitingReserve = false,
                recoveringNetwork = recoveringPhysicalPath
            ),
            activeConfigurationId = currentConfig?.id,
            targetConfigurationId = null,
            ownsResources = owned
        )
    }

    private fun scheduleNetworkRecoveryRetry(network: Network, request: Long, revision: Long) {
        synchronized(lifecycleStateLock) {
            if (!ownsLifecycleRequest(request) || stopping || serviceDestroyed) return
            val delay = networkRecoveryRetryBudget.nextDelay(request, network.networkHandle, revision) ?: return
            pendingNetworkRecoveryRetry?.let(mainHandler::removeCallbacks)
            val retry = Runnable {
                if (serviceDestroyed || stopping || !ownsLifecycleRequest(request)) return@Runnable
                enqueueLifecycle {
                    if (serviceDestroyed || stopping || !ownsLifecycleRequest(request) || lastNetworkAvailable) {
                        return@enqueueLifecycle
                    }
                    val cm = getSystemService(ConnectivityManager::class.java) ?: return@enqueueLifecycle
                    if (findUnderlyingNetwork() != network) return@enqueueLifecycle
                    val caps = cm.getNetworkCapabilities(network) ?: return@enqueueLifecycle
                    if (!caps.isUsableUnderlyingNetwork() || !caps.toUnderlyingNetworkFingerprint().notSuspended) {
                        return@enqueueLifecycle
                    }
                    handlePathUpdate(network, true, caps)
                }
            }
            pendingNetworkRecoveryRetry = retry
            mainHandler.postDelayed(retry, delay)
        }
    }

    private fun transportBitmask(caps: NetworkCapabilities): Int {
        var mask = 0
        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) mask = mask or 0x1
        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR)) mask = mask or 0x2
        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)) mask = mask or 0x4
        if (caps.hasTransport(NetworkCapabilities.TRANSPORT_BLUETOOTH)) mask = mask or 0x8
        return mask
    }

    private fun transportSummary(mask: Int): String {
        val parts = mutableListOf<String>()
        if (mask and 0x1 != 0) parts.add("Wi-Fi")
        if (mask and 0x2 != 0) parts.add("Cellular")
        if (mask and 0x4 != 0) parts.add("Ethernet")
        if (mask and 0x8 != 0) parts.add("Bluetooth")
        return if (parts.isEmpty()) "unknown" else parts.joinToString("+")
    }

    @Volatile private var notificationHealth: pw.idrug.connections.connection.HealthState? = null

    /** Evidence publication shares command acceptance's lock, so a completed STOP wins. */
    internal fun publishHealthIfCurrent(request: Long, pathGeneration: Long?, publication: () -> Unit): Boolean {
        var published = false
        lifecycleRequest.publishIfCurrent(request) {
            if (!serviceDestroyed && liveInstance === this && failoverToken() == request &&
                (pathGeneration == null || socketBinding.snapshot().generation == pathGeneration)) {
                publication()
                published = true
            }
        }
        return published
    }

    internal fun refreshHealthNotification(request: Long, health: pw.idrug.connections.connection.ConnectionHealthSnapshot) {
        val quality = health.status.takeIf {
            it == pw.idrug.connections.connection.HealthState.DEGRADED
        }
        synchronized(lifecycleStateLock) {
            if (failoverToken() != request || notificationHealth == quality) return
            notificationHealth = quality
        }
        showForegroundNotification(currentConfig?.name.orEmpty(), connected = true, request = request)
    }

    private fun notificationContent(configName: String?, connected: Boolean): ConnectionNotificationContent {
        val prefs = getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
        val detailed = prefs.getBoolean("detailedNotification", true)
        val liveUpdatesEnabled = prefs.getBoolean("liveUsageChip", false)
        val cleanConfigName = configName?.let(::cleanProfileName)
        val speed = if (connected && liveUpdatesEnabled) currentNotificationSpeed() else null
        val statusTitle = getString(
            if (connected) {
                pw.idrug.connections.R.string.vpn_notification_connected
            } else {
                pw.idrug.connections.R.string.vpn_notification_connecting
            }
        )
        val contentDetail = when {
            connected && notificationHealth == pw.idrug.connections.connection.HealthState.DEGRADED ->
                getString(pw.idrug.connections.R.string.health_quality_degraded)
            connected && detailed && cleanConfigName != null && speed != null -> getString(
                pw.idrug.connections.R.string.vpn_notification_connected_profile_speed,
                cleanConfigName,
                speed
            )
            detailed && cleanConfigName != null -> cleanConfigName
            else -> null
        }
        return ConnectionNotificationContent(
            title = statusTitle,
            detail = contentDetail,
            promoted = liveUpdatesEnabled,
            shortText = if (liveUpdatesEnabled) speed ?: if (connected) "Online" else "VPN" else null
        )
    }

    private fun buildNotification(content: ConnectionNotificationContent): Notification {
        val channelId = NotificationChannels.CONNECTION

        val contentIntent = PendingIntent.getActivity(
            this, 0,
            Intent(this, HomeActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )

        // Disconnect action
        val disconnectIntent = PendingIntent.getService(
            this, 1,
            Intent(this, IDrugVpnService::class.java).apply { action = ACTION_STOP },
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val disconnectAction = NotificationCompat.Action.Builder(
            0,
            getString(pw.idrug.connections.R.string.home_disconnect),
            disconnectIntent
        ).build()

        return NotificationCompat.Builder(this, channelId)
            .setContentTitle(content.title)
            .apply { content.detail?.let(::setContentText) }
            .setSmallIcon(pw.idrug.connections.R.drawable.ic_tile)
            .setOngoing(true)
            .setLocalOnly(true)
            .setSilent(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            // The opt-in speed chip is the app's only promoted Live Update. Latency tests use
            // their own ordinary foreground progress notification and never compete for it.
            .setRequestPromotedOngoing(content.promoted)
            .apply { content.shortText?.let(::setShortCriticalText) }
            .setContentIntent(contentIntent)
            .addAction(disconnectAction)
            .build()
    }

    private fun currentNotificationSpeed(): String {
        val now = SystemClock.elapsedRealtime()
        val current = getStats()
        val elapsed = (now - lastNotificationSampleAt).coerceAtLeast(1L)
        val rxPerSecond = ((current.first - lastNotificationRx).coerceAtLeast(0L) * 1000.0) / elapsed
        val txPerSecond = ((current.second - lastNotificationTx).coerceAtLeast(0L) * 1000.0) / elapsed
        lastNotificationRx = current.first
        lastNotificationTx = current.second
        lastNotificationSampleAt = now
        return "↓ ${formatRate(rxPerSecond)} · ↑ ${formatRate(txPerSecond)}"
    }

    private fun formatRate(bytesPerSecond: Double): String = when {
        bytesPerSecond >= 1024.0 * 1024.0 -> String.format(
            java.util.Locale.US,
            "%.1f MB/s",
            bytesPerSecond / (1024.0 * 1024.0)
        )
        bytesPerSecond >= 1024.0 -> String.format(
            java.util.Locale.US,
            "%.0f KB/s",
            bytesPerSecond / 1024.0
        )
        else -> "${bytesPerSecond.toLong()} B/s"
    }

    private fun cleanProfileName(raw: String): String = raw
        .substringBefore("| 🚀")
        .substringBefore("| iDrug")
        .trim()
        .take(48)
        .ifBlank { "iDrug Connections" }

    private fun selectedDnsServers(provider: String?): List<String> = when (provider) {
        "google" -> listOf("8.8.8.8", "8.8.4.4")
        "adguard" -> listOf("94.140.14.14", "94.140.15.15")
        else -> listOf("1.1.1.1", "1.0.0.1")
    }

    private fun currentPreferences(): SharedPreferences =
        getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)

    private fun selectedCore(): ProxyCoreChoice = ProxyCoreChoice.fromPreference(
        currentPreferences().getString(ProxyCoreChoice.PREFERENCE, null))

    private fun loadRoutingDescriptor(): String? =
        routingDescriptorReader.read(File(filesDir, "routing.json"))

    private fun xrayOptions(config: ProxyConfiguration): XrayConfigurationOptions {
        val prefs = currentPreferences()
        val muxEnabled = prefs.getBoolean(
            SystemTrafficRule.MUX.preferenceKey,
            SystemTrafficRule.MUX.defaultEnabled
        )
        return XrayConfigurationOptions(
            applyDownloadedSmartRules = config.fullProfile?.hasRoutingRules == false &&
                pw.idrug.connections.connection.resolveUserWebsiteRoutingMode(prefs.getString("userProxyMode", null),
                    prefs.getString("proxyMode", null)) == pw.idrug.connections.connection.WebsiteRoutingMode.SMART,
            diagnosticLoggingEnabled = IDrugDiagnostics.isEnabled(),
            // The local-SOCKS topology does not pass this fd to Xray, but the
            // shared configuration model keeps it for direct-TUN unit tests.
            tunFd = tunFd?.fd ?: -1,
            mtu = BuildConfig.TUNNEL_MTU,
            ipv6Enabled = false,
            dnsProvider = prefs.getString("dnsProvider", "cloudflare") ?: "cloudflare",
            dnsHijackEnabled = prefs.getBoolean(
                SystemTrafficRule.DNS_HIJACK.preferenceKey,
                SystemTrafficRule.DNS_HIJACK.defaultEnabled
            ),
            trafficSniffingEnabled = prefs.getBoolean(
                SystemTrafficRule.TRAFFIC_SNIFFING.preferenceKey,
                SystemTrafficRule.TRAFFIC_SNIFFING.defaultEnabled
            ),
            blockQuicEnabled = prefs.getBoolean(
                SystemTrafficRule.BLOCK_QUIC.preferenceKey,
                SystemTrafficRule.BLOCK_QUIC.defaultEnabled
            ),
            // Recompute for the configuration actually being started. A process
            // can die after a different pending switch wrote its effective mode.
            globalProxy = pw.idrug.connections.connection.effectiveWebsiteRoutingMode(
                userMode = pw.idrug.connections.connection.resolveUserWebsiteRoutingMode(
                    prefs.getString("userProxyMode", null), prefs.getString("proxyMode", null)),
                serverManaged = config.usesServerManagedRouting()
            ) == pw.idrug.connections.connection.WebsiteRoutingMode.GLOBAL,
            muxEnabled = muxEnabled,
            xudpEnabled = muxEnabled && prefs.getBoolean(
                SystemTrafficRule.XUDP.preferenceKey,
                SystemTrafficRule.XUDP.defaultEnabled
            ),
            // XHTTP owns its own XMUX, while Vision is intentionally not
            // wrapped in generic Mux. This matches current Xray guidance.
            muxCompatible = config.outboundProtocol ==
                pw.idrug.connections.engine.data.model.OutboundProtocol.VLESS &&
                config.transport != "xhttp" &&
                !config.flow.orEmpty().contains("vision", ignoreCase = true)
        )
    }

    /** Updates the notification text (e.g., after config switch). */
    private fun updateNotification(configName: String) {
        if (
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) return
        val content = notificationContent(configName, isRunning)
        notificationPublisher.publish(content) {
            NotificationManagerCompat.from(this)
                .notify(NOTIFICATION_ID, buildNotification(content))
        }
    }

    /** Returns current traffic statistics (bytes in/out). */
    fun getStats(): Pair<Long, Long> {
        amneziaWgTunnel?.let { return it.traffic() }
        hevTunnel?.let { return it.traffic() }
        return xrayCore?.traffic() ?: (0L to 0L)
    }

    private fun retainContinuity(fd: ParcelFileDescriptor) {
        val next = ParcelFileDescriptor.dup(fd.fileDescriptor)
        continuityFd?.close()
        continuityFd = next
    }

    internal fun failoverToken(): Long? = synchronized(lifecycleStateLock) {
        if (runtimeRequestedConnectionNonce == null || lifecycleState == LifecycleState.STOPPING ||
            lifecycleState == LifecycleState.IDLE) null
        else if (isRunning) lifecycleRequest.get() else null
    }

    internal val nativeAutomaticSelection: Boolean get() = currentConfig?.fullProfile?.automatic == true

    internal fun failoverTransitioning(): Boolean =
        lifecycleState == LifecycleState.PREPARING || lifecycleState == LifecycleState.CONNECTING || stopping

    /** Cached identity for timer invalidation. No ConnectivityManager calls on passive traffic. */
    internal fun healthPathGeneration(): Long? {
        if (physicalPathAvailable != true || recoveringPhysicalPath) return null
        val selected = socketBinding.snapshot()
        val network = selected.network ?: return null
        synchronized(networkCapabilityFingerprints) {
            if (networkCapabilityFingerprints[network]?.captivePortal == true ||
                networkInterruptions.revision(network) != 0L) return null
        }
        return selected.generation
    }

    internal fun failoverNetworkGeneration(): Pair<Long, Long>? {
        val network = findUnderlyingNetwork() ?: return null
        val caps = getSystemService(ConnectivityManager::class.java)?.getNetworkCapabilities(network) ?: return null
        if (!caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) ||
            caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ||
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_CAPTIVE_PORTAL)) return null
        val selected = socketBinding.snapshot()
        // During a handover the newly preferred path can differ from the path
        // still owned by the active tunnel. Neither its failures nor a reserve
        // probe on that new path may justify switching the old tunnel.
        // Core-failure cleanup clears the selected socket path but retains the
        // VPN fd for automatic recovery. In that one state, probe the current
        // physical path; a normal handover must still wait for route ownership.
        if (!pw.idrug.connections.connection.FailoverNetworkPathPolicy.canProbe(
                network.networkHandle, selected.network?.networkHandle, false)) return null
        return network.networkHandle to selected.generation
    }

    /** Layered evidence; an excluded UID cannot prove the packet path. */
    internal suspend fun probeConnectionHealth(request: Long): pw.idrug.connections.connection.ConnectionHealthProbe {
        val awg = amneziaWgTunnel != null
        val core = if (awg) null else probeActiveTraffic(request)
        if (failoverToken() != request) return pw.idrug.connections.connection.ConnectionHealthProbe(null, null)
        val eligible = if (allowedApplications.isNotEmpty()) packageName in allowedApplications || awg
            else awg // Xray's effective exclude-list always excludes this UID.
        val path = if (eligible) probeActiveTraffic(request, vpnPath = true) else null
        return pw.idrug.connections.connection.ConnectionHealthProbe(core, path, bypassed = !eligible)
    }

    private fun ownedProbeNetwork(): android.net.Network? {
        val cm = getSystemService(ConnectivityManager::class.java) ?: return null
        @Suppress("DEPRECATION")
        val candidates = cm.allNetworks.filter { network ->
            cm.getNetworkCapabilities(network)?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            return candidates.singleOrNull { network ->
                cm.getNetworkCapabilities(network)?.ownerUid == android.os.Process.myUid()
            }
        }
        // API24-29 has no ownerUid. Match a unique visible VPN to this prepared
        // package and the actual configured interface, never an arbitrary VPN.
        // AWG transfers its fd to native code, so tunFd alone is not ownership.
        if (!hasTunnelCore || (tunFd == null && amneziaWgTunnel?.isReady != true) ||
            runCatching { VpnService.prepare(this) != null }.getOrDefault(true)) return null
        val expected = if (amneziaWgTunnel != null) {
            val raw = currentConfig?.amneziaWgConfig ?: return null
            runCatching { AmneziaWgConfigSupport.parseForEngine(raw).getInterface().addresses
                .map { it.address }.toSet() }.getOrNull() ?: return null
        } else {
            setOf(java.net.InetAddress.getByName("192.0.2.2"), java.net.InetAddress.getByName("2001:db8::2"))
        }
        if (expected.isEmpty()) return null
        return candidates.singleOrNull { network ->
            val links = runCatching { cm.getLinkProperties(network) }.getOrNull()
            links != null && matchesLegacyVpnAddresses(expected, links.linkAddresses.map { it.address }.toSet())
        }
    }

    /** null means no safe probe route, not a failed server. Never holds a lifecycle/controller lock. */
    internal suspend fun probeActiveTraffic(request: Long, vpnPath: Boolean = amneziaWgTunnel != null): Boolean? {
        if (failoverToken() != request) return null
        if (!hasTunnelCore) return false
        val builder = SHARED_PROBE_HTTP_CLIENT.newBuilder()
            .connectionPool(okhttp3.ConnectionPool(0, 1, TimeUnit.SECONDS))
            .connectTimeout(4, TimeUnit.SECONDS).readTimeout(4, TimeUnit.SECONDS)
            .callTimeout(5, TimeUnit.SECONDS)
            .followRedirects(false).followSslRedirects(false).retryOnConnectionFailure(false)
        var selectedVpn: android.net.Network? = null
        if (vpnPath) {
            val config = currentConfig ?: return null
            val routes = config.amneziaWgConfig?.let {
                pw.idrug.connections.engine.data.model.AmneziaWgConfigSupport.parseForEngine(it)
                    .peers.flatMap { peer -> peer.allowedIps }
            }
            val ipv4 = routes == null || routes.any { it.mask == 0 && it.address is java.net.Inet4Address }
            val ipv6 = routes == null || routes.any { it.mask == 0 && it.address !is java.net.Inet4Address }
            // Internet endpoints cannot diagnose a deliberately LAN-only tunnel.
            if (!ipv4) return null
            val vpn = ownedProbeNetwork() ?: return null
            selectedVpn = vpn
            builder.proxy(Proxy.NO_PROXY).socketFactory(vpn.socketFactory)
                .dns { host -> vpn.getAllByName(host).filterIsInstance<java.net.Inet4Address>() }
        } else {
            val core = xrayCore?.takeIf { it.isReady } ?: return false
            if (hevTunnel?.isReady != true) return false
            // Separate inbound is forced to the active proxy before all DIRECT/user rules.
            // Pinned Xray's SOCKS inbound also handles authenticated HTTP CONNECT.
            // OkHttp's SOCKS path has no scoped credentials; never install a
            // process-global java.net.Authenticator or leave a no-auth health port.
            builder.proxy(Proxy(Proxy.Type.HTTP, InetSocketAddress("127.0.0.1", core.healthProxyPort())))
                .proxyAuthenticator { _, response ->
                    if (response.request.header("Proxy-Authorization") != null) null
                    else response.request.newBuilder().header("Proxy-Authorization",
                        okhttp3.Credentials.basic(core.localCredentials.username, core.localCredentials.password))
                        .build()
                }
        }
        val client = builder.build()
        synchronized(lifecycleStateLock) {
            if (failoverToken() != request) {
                return null
            }
            activeProbeClient = client
        }
        try {
            val healthy = pw.idrug.connections.engine.data.network.trafficHealthProbe { url ->
                failoverToken() == request && (selectedVpn == null || ownedProbeNetwork() == selectedVpn) &&
                    pw.idrug.connections.engine.data.network.probeHttp(client, url) > 0
            }
            if (failoverToken() == request) {
                IDrugDiagnostics.mark(if (healthy) "active tunnel health success" else "active tunnel health failure")
            }
            return if (failoverToken() == request && (selectedVpn == null || ownedProbeNetwork() == selectedVpn)) healthy else null
        } finally {
            synchronized(lifecycleStateLock) { if (activeProbeClient === client) activeProbeClient = null }
            client.dispatcher.cancelAll()
            client.connectionPool.evictAll()
        }
    }

    /** Updates proxy server addresses to prevent routing loops. */
    fun updateProxyServerAddresses(addresses: List<String>) {
        // Xray sockets are protected directly; endpoint addresses do not need
        // an exclusion list in the packet frontend.
    }

    /** Returns whether the VPN is currently running. */
    val isRunning: Boolean
        get() = lifecycleState == LifecycleState.CONNECTED && (
            amneziaWgTunnel?.isReady == true ||
                (xrayCore?.isReady == true && hevTunnel?.isReady == true)
            )

    val hasActiveResources: Boolean
        get() = hasTunnelCore || tunFd != null || continuityFd != null || stopping || pendingNetworkStart != null

    val activeConfigurationId: java.util.UUID?
        get() = currentConfig?.id

    val activeConnectionNonce: Long?
        get() = acknowledgedConnectionNonce

    companion object {
        @Volatile internal var liveInstance: IDrugVpnService? = null
            private set
        private const val TAG = "iDrugConnectionsVPN"
        private const val NOTIFICATION_ID = 1
        private const val STACK_OPERATION_TIMEOUT_SECONDS = 10L
        private const val LIVE_NOTIFICATION_INTERVAL_MS = 5_000L
        private const val PACKAGE_POLICY_REFRESH_DELAY_MS = 750L
        private const val XRAY_SETTINGS_REBUILD_DELAY_MS = 500L
        private const val NETWORK_PATH_DEBOUNCE_MS = 200L
        private const val AWG_DNS_RESOLUTION_ATTEMPTS = 3
        private const val AWG_DNS_RETRY_DELAY_MS = 500L
        private const val WAKE_PATH_REFRESH_MIN_SLEEP_SECONDS = 30L
        private const val SCREEN_OFF_QUIESCE_DELAY_MS = 25_000L
        private val SHARED_PROBE_HTTP_CLIENT: OkHttpClient by lazy {
            val probeExecutor = java.util.concurrent.ThreadPoolExecutor(
                0, 4, 30L, TimeUnit.SECONDS,
                java.util.concurrent.SynchronousQueue()
            ) { r -> Thread(r, "idrug-health-probe").apply { isDaemon = true } }
            OkHttpClient.Builder()
                .dispatcher(okhttp3.Dispatcher(probeExecutor))
                .connectionPool(okhttp3.ConnectionPool(0, 1, TimeUnit.SECONDS))
                .build()
        }
        const val ACTION_START = "pw.idrug.connections.START"
        const val ACTION_STOP = "pw.idrug.connections.STOP"
        const val ACTION_SWITCH_CONFIG = "pw.idrug.connections.SWITCH_CONFIG"
        const val ACTION_REFRESH_NOTIFICATION = "pw.idrug.connections.REFRESH_NOTIFICATION"
        const val ACTION_RUNTIME_SETTINGS_APPLIED =
            "pw.idrug.connections.RUNTIME_SETTINGS_APPLIED"
        const val EXTRA_CONFIG = "config"
        const val EXTRA_ALLOWED_APPLICATIONS = "allowedApplications"
        const val EXTRA_DISALLOWED_APPLICATIONS = "disallowedApplications"
        const val EXTRA_CONNECTION_NONCE = "connectionNonce"
        const val EXTRA_RUNTIME_APPLY_SCOPE = "runtimeApplyScope"
        const val EXTRA_RUNTIME_APPLY_SUCCESS = "runtimeApplySuccess"

        private val processOwnership = ProcessVpnOwnership()
        private data class RejectedConnectionCommand(val nonce: Long, val reason: String)
        @Volatile private var rejectedConnectionCommand: RejectedConnectionCommand? = null

        internal fun connectionCommandRejection(nonce: Long): String? =
            rejectedConnectionCommand?.takeIf { it.nonce == nonce }?.reason

        internal fun observedRequestedConnectionNonce(): Long? =
            liveInstance?.runtimeRequestedConnectionNonce


    }
}
