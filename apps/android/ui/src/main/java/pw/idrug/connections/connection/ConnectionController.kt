package pw.idrug.connections.connection

import android.content.ComponentName
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.ServiceConnection
import android.net.VpnService
import android.os.IBinder
import android.os.SystemClock
import androidx.core.content.ContextCompat
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.vpn.IDrugVpnService
import pw.idrug.connections.vpn.logging.IDrugDiagnostics
import pw.idrug.connections.storage.IDrugPreferences
import java.util.UUID
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json

enum class ConnectionState {
    DISCONNECTED,
    CONNECTING,
    CONNECTED,
    DISCONNECTING,
    ERROR
}

data class ConnectionTraffic(val downloadedBytes: Long, val uploadedBytes: Long)

/** Entitlement revocation must stop its owner, never an unaccepted switch's unrelated tunnel. */
internal fun shouldStopBlockedConnection(
    blocked: Boolean,
    desiredMatches: Boolean,
    previousMatches: Boolean,
    pending: Boolean,
    activeMatches: Boolean,
    pendingAccepted: Boolean
): Boolean = blocked && (desiredMatches || previousMatches) &&
    (!pending || activeMatches || pendingAccepted || previousMatches)

internal data class ApplicationRoutingSelection(
    val allowed: List<String>,
    val disallowed: List<String>
)

internal fun AppRoutingSettings.toApplicationRoutingSelection(): ApplicationRoutingSelection =
    when (mode) {
        AppRoutingMode.ALL -> ApplicationRoutingSelection(emptyList(), emptyList())
        AppRoutingMode.ONLY_SELECTED -> ApplicationRoutingSelection(
            allowed = selectedApplications,
            disallowed = emptyList()
        )
        AppRoutingMode.EXCEPT_SELECTED -> ApplicationRoutingSelection(
            allowed = emptyList(),
            disallowed = selectedApplications
        )
    }

internal fun AppRoutingSettings.requireSafeForConnection() {
    require(mode != AppRoutingMode.ONLY_SELECTED || selectedApplications.isNotEmpty()) {
        "Выберите хотя бы одно приложение для режима «Только выбранные»"
    }
}

internal fun mapConnectionState(
    lifecycleState: IDrugVpnService.LifecycleState?
): ConnectionState = when (lifecycleState) {
    IDrugVpnService.LifecycleState.CONNECTED -> ConnectionState.CONNECTED
    IDrugVpnService.LifecycleState.PREPARING,
    IDrugVpnService.LifecycleState.CONNECTING -> ConnectionState.CONNECTING
    IDrugVpnService.LifecycleState.STOPPING -> ConnectionState.DISCONNECTING
    IDrugVpnService.LifecycleState.ERROR -> ConnectionState.ERROR
    IDrugVpnService.LifecycleState.IDLE,
    null -> ConnectionState.DISCONNECTED
}

internal fun mayReleaseTerminalBinding(
    lifecycleState: IDrugVpnService.LifecycleState?,
    hasActiveResources: Boolean,
    hasPendingConnect: Boolean
): Boolean = lifecycleState == IDrugVpnService.LifecycleState.IDLE &&
    !hasActiveResources &&
    !hasPendingConnect

internal fun observedConnectionState(service: IDrugVpnService.LifecycleState?, pending: Boolean, detached: ConnectionState): ConnectionState {
    val mapped = service?.let(::mapConnectionState) ?: detached
    return if (pending && mapped == ConnectionState.DISCONNECTED) ConnectionState.CONNECTING else mapped
}

/** iDrug-facing lifecycle adapter for the embedded proxy engine. */
class ConnectionController(
    context: Context,
    private val profileStore: ConnectionProfileStore
) {
    private val context = context.applicationContext
    private val json = Json { ignoreUnknownKeys = true }
    private val lock = Any()
    // Commands are serialized and generation-checked by IDrugVpnService. Do not
    // hold a client-side lock while polling: tile/notification STOP must be able
    // to supersede an in-flight START immediately, as in the working 2.0.1 flow.
    private val connectionNonce = AtomicLong(0L)

    private var vpnService: IDrugVpnService? = null
    private var bindingState = BindingState.UNBOUND
    private var bindingSession: BindingSession? = null
    private var commandGeneration = 0L
    private var pendingConnectCommand: Long? = null
    private var pendingConnectionNonce: Long? = null
    private var pendingPreviousRunningName: String? = null
    private var cachedLastError: String? = null
    private var detachedState = ConnectionState.DISCONNECTED

    /** Token returned by the immediate STOP request and consumed by its waiter. */
    class DisconnectRequest internal constructor(internal val generation: Long)

    private val tunnelStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            releaseBindingIfTerminal()
        }
    }

    init {
        // The controller belongs to Application, so this receiver has the same
        // process lifetime. It releases the retained Binder even when STOP came
        // from the notification or VPN permission was revoked with no Activity.
        ContextCompat.registerReceiver(
            context,
            tunnelStateReceiver,
            IntentFilter(ACTION_TUNNEL_STATE_CHANGED),
            ContextCompat.RECEIVER_NOT_EXPORTED
        )
    }

    val runningProfileName: String?
        get() = synchronized(lock) {
            if ((vpnService ?: IDrugVpnService.liveInstance)?.isRunning == true) profileStore.runningProfileName else null
        }

    val activeConfigurationId: UUID?
        get() = synchronized(lock) { (vpnService ?: IDrugVpnService.liveInstance)?.activeConfigurationId }

    val lastError: String?
        get() = synchronized(lock) { (vpnService ?: IDrugVpnService.liveInstance)?.lastError ?: cachedLastError }

    val isFailoverHolding: Boolean
        get() = synchronized(lock) { (vpnService ?: IDrugVpnService.liveInstance)?.failoverHolding == true }

    /** Cached service facts only: UI observation performs no connectivity calls. */
    val recoverySnapshot: ConnectionRecoverySnapshot
        get() = synchronized(lock) {
            (vpnService ?: IDrugVpnService.liveInstance)?.recoverySnapshot()
                ?: ConnectionRecoverySnapshot()
        }

    val automaticTargetConfigurationId: UUID?
        get() = synchronized(lock) { (vpnService ?: IDrugVpnService.liveInstance)?.automaticTargetConfigurationId }

    val isAutomaticallyReconnecting: Boolean
        get() = synchronized(lock) {
            val service = vpnService ?: IDrugVpnService.liveInstance
            service?.automaticFailoverChecking == true || service?.failoverHolding == true
        }

    fun state(): ConnectionState = synchronized(lock) {
        val service = vpnService ?: IDrugVpnService.liveInstance
        val observed = observedConnectionState(service?.lifecycleState,
            pendingConnectCommand != null, detachedState)
        if (service?.failoverHolding == true ||
            (service?.automaticFailoverChecking == true && observed == ConnectionState.CONNECTED)) return ConnectionState.CONNECTING
        if (observed == ConnectionState.DISCONNECTED && service?.lastError != null) ConnectionState.ERROR else observed
    }

    fun traffic(): ConnectionTraffic {
        val bytes = synchronized(lock) { (vpnService ?: IDrugVpnService.liveInstance)?.takeIf { it.isRunning }?.getStats() }
            ?: (0L to 0L)
        return ConnectionTraffic(downloadedBytes = bytes.first, uploadedBytes = bytes.second)
    }

    internal fun stopBlockedSubscription(name: String) = synchronized(lock) {
        val service = vpnService ?: IDrugVpnService.liveInstance
        val activeBelongsToName = service?.activeConfigurationId?.let { id ->
            profileStore.loadProfiles(name).any { it.id == id }
        } == true
        val acceptedPending = pendingConnectCommand != null && pendingConnectionNonce != null &&
            IDrugVpnService.observedRequestedConnectionNonce() == pendingConnectionNonce
        val wasRunningBeforePending = pendingPreviousRunningName == name
        if (shouldStopBlockedConnection(
                blocked = profileStore.isConnectionBlocked(name),
                desiredMatches = profileStore.runningProfileName == name,
                previousMatches = wasRunningBeforePending,
                pending = pendingConnectCommand != null,
                activeMatches = activeBelongsToName,
                pendingAccepted = acceptedPending)) {
            requestDisconnect()
        }
    }

    /** Only enqueue under the controller lock. Network I/O never holds this lock. */
    internal fun switchAutomatically(
        expectedRevision: Long,
        service: IDrugVpnService,
        expectedRequest: Long,
        profileName: String,
        configuration: ProxyConfiguration
    ): Long? = synchronized(lock) {
        if (commandGeneration != expectedRevision || pendingConnectCommand != null ||
            IDrugVpnService.liveInstance !== service || service.failoverToken() != expectedRequest) return null
        if (!pw.idrug.connections.play.PlayTunnelPolicy.accepts(configuration)) return null
        if (profileStore.isConnectionBlocked(profileName)) return null
        if (!pw.idrug.connections.play.PlayConsentStore.accepted(context)) return null
        if (!applyEffectiveRoutingMode(configuration, expectedRevision)) return null
        val prepared = prepareConfiguration(configuration)
        service.switchAutomatically(expectedRequest, prepared)?.also {
            profileStore.runningProfileName = profileName
            profileStore.lastProfileName = profileName
            notifyControllerStateChanged()
        }
    }

    internal fun confirmAutomaticConnection(
        expectedRevision: Long,
        service: IDrugVpnService,
        request: Long,
        profileName: String? = null,
        configuration: ProxyConfiguration? = null
    ): Boolean = synchronized(lock) {
        if (commandGeneration != expectedRevision || pendingConnectCommand != null ||
            IDrugVpnService.liveInstance !== service || service.failoverToken() != request) return false
        if (profileName != null && configuration != null) {
            profileStore.selectProfile(profileName, configuration)
            profileStore.lastProfileName = profileName
        }
        service.confirmAutomaticConnection(request)
        true
    }

    fun connect(
        profileName: String,
        configuration: ProxyConfiguration,
        routing: AppRoutingSettings,
        expectedGeneration: Long? = null
    ): ConnectionState {
        check(!profileStore.isConnectionBlocked(profileName)) {
            context.getString(pw.idrug.connections.R.string.subscription_device_limit_blocked)
        }
        check(pw.idrug.connections.play.PlayConsentStore.accepted(context)) {
            context.getString(pw.idrug.connections.R.string.play_vpn_consent_required)
        }
        require(pw.idrug.connections.play.PlayTunnelPolicy.accepts(configuration)) {
            context.getString(pw.idrug.connections.R.string.play_encrypted_tunnel_required)
        }
        pw.idrug.connections.engine.data.network.ConfigurationProbeClient.cancelBeforeConnection()
        kotlinx.coroutines.runBlocking(kotlinx.coroutines.Dispatchers.Main.immediate) {
            pw.idrug.connections.Application.getLatencyTestCoordinator().cancelAll()
        }
        val controllerCommand = synchronized(lock) {
            if (expectedGeneration != null && commandGeneration != expectedGeneration) return state()
            beginConnectCommand()
        }
        try {
            return connectCommand(controllerCommand, profileName, configuration, routing)
        } catch (failure: Exception) {
            synchronized(lock) {
                val activeService = vpnService ?: IDrugVpnService.liveInstance
                if (commandGeneration == controllerCommand && activeService?.isRunning == true &&
                    activeService.activeConfigurationId != configuration.id) {
                    val activeId = activeService.activeConfigurationId
                    profileStore.profileNames().firstNotNullOfOrNull { name ->
                        profileStore.loadProfiles(name).firstOrNull { it.id == activeId }?.let { name to it }
                    }?.let { (name, activeConfiguration) ->
                        profileStore.runningProfileName = name
                        applyEffectiveRoutingMode(activeConfiguration, controllerCommand)
                    }
                }
                if (commandGeneration == controllerCommand && vpnService == null) {
                    cachedLastError = failure.message
                    detachedState = ConnectionState.ERROR
                }
            }
            throw failure
        } finally {
            synchronized(lock) {
                if (pendingConnectCommand == controllerCommand) {
                    pendingConnectCommand = null
                    pendingConnectionNonce = null
                    pendingPreviousRunningName = null
                }
            }
            releaseBindingIfTerminal()
            // Service IDLE can arrive while pendingConnectCommand still masks it
            // as CONNECTING. Publish again after removing that command overlay.
            notifyControllerStateChanged()
        }
    }

    private fun connectCommand(
        controllerCommand: Long,
        profileName: String,
        configuration: ProxyConfiguration,
        routing: AppRoutingSettings
    ): ConnectionState {
        // An empty Android allowed-app list means "all applications", not
        // "none". Refuse stale/corrupt ONLY_SELECTED state so an intended
        // bypass can never silently turn into a device-wide tunnel.
        routing.requireSafeForConnection()
        check(VpnService.prepare(context) == null) {
            "Разрешите iDrug Connections создать VPN или отключите другой VPN-клиент"
        }
        val previousRunningName = synchronized(lock) { profileStore.runningProfileName }
        val previousConfiguration = synchronized(lock) {
            (vpnService ?: IDrugVpnService.liveInstance)?.activeConfigurationId?.let { id ->
                previousRunningName?.let(profileStore::loadProfiles)?.firstOrNull { it.id == id }
            }
        }
        if (!applyEffectiveRoutingMode(configuration, controllerCommand)) return state()
        val prepared = prepareConfiguration(configuration)
        if (!persistProxyServerAddresses(prepared, controllerCommand)) return state()
        if (!bindToService(controllerCommand)) {
            if (!isCurrentCommand(controllerCommand)) return state()
            error("Не удалось подключиться к VPN-сервису")
        }

        // Per-app routing decides which Android apps enter the VPN. Smart routing then
        // decides how website traffic from those apps is handled, so the two layers are
        // orthogonal and the user's app selection must also apply to Smart locations.
        val applicationRouting = routing.toApplicationRoutingSelection()
        val intent = Intent(context, IDrugVpnService::class.java).apply {
            // Match the proven 2.0.1 contract: SWITCH is used only when the
            // bound service already owns a live/preparing tunnel. A cold start
            // never enters the switch path merely because stale process-local
            // state survived a previous command.
            val service = synchronized(lock) { vpnService }
            val serviceOwnsTunnel = service != null && (
                service.isRunning ||
                    service.lifecycleState == IDrugVpnService.LifecycleState.PREPARING ||
                    service.lifecycleState == IDrugVpnService.LifecycleState.CONNECTING ||
                    service.lifecycleState == IDrugVpnService.LifecycleState.CONNECTED
                )
            action = if (serviceOwnsTunnel) {
                IDrugVpnService.ACTION_SWITCH_CONFIG
            } else {
                IDrugVpnService.ACTION_START
            }
            putExtra(
                IDrugVpnService.EXTRA_CONFIG,
                json.encodeToString(ProxyConfiguration.serializer(), prepared)
            )
            putStringArrayListExtra(
                IDrugVpnService.EXTRA_ALLOWED_APPLICATIONS,
                ArrayList(applicationRouting.allowed)
            )
            putStringArrayListExtra(
                IDrugVpnService.EXTRA_DISALLOWED_APPLICATIONS,
                ArrayList(applicationRouting.disallowed)
            )
            putExtra(
                IDrugVpnService.EXTRA_CONNECTION_NONCE,
                connectionNonce.incrementAndGet()
            )
        }
        val expectedNonce = intent.getLongExtra(IDrugVpnService.EXTRA_CONNECTION_NONCE, 0L)
        val dispatched = synchronized(lock) {
            if (commandGeneration != controllerCommand) {
                false
            } else {
                check(!profileStore.isConnectionBlocked(profileName)) {
                    context.getString(pw.idrug.connections.R.string.subscription_device_limit_blocked)
                }
                profileStore.runningProfileName = profileName
                profileStore.lastProfileName = profileName
                pendingConnectionNonce = expectedNonce
                ContextCompat.startForegroundService(context, intent)
                true
            }
        }
        if (!dispatched) return state()

        if (waitForStartAcknowledgement(prepared.id, expectedNonce, controllerCommand) ==
            ConnectionStartWaitDecision.FAILED) {
            IDrugVpnService.connectionCommandRejection(expectedNonce)?.let { reason ->
                synchronized(lock) {
                    if (commandGeneration == controllerCommand) {
                        profileStore.runningProfileName = previousRunningName
                        previousConfiguration?.let { applyEffectiveRoutingMode(it, controllerCommand) }
                        throw IllegalStateException(reason)
                    }
                }
            }
            val stillCurrent =
                isCurrentCommand(controllerCommand) &&
                    IDrugVpnService.observedRequestedConnectionNonce() == expectedNonce
            if (!stillCurrent) {
                val currentState = state()
                return currentState
            }
            val error = lastError ?: "VPN не успел перейти в рабочее состояние"
            val stopRequest = requestDisconnectIfCurrent(controllerCommand)
            if (stopRequest != null) {
                val stopped = waitUntilStopped(stopRequest)
                if (stopped) releaseStoppedBinding(stopRequest)
            }
            throw IllegalStateException(error)
        }
        // An accepted offline start remains CONNECTING. Release this blocking
        // waiter instead of sending STOP after 40s; the Service owns the pending
        // command until its physical-network callback or an explicit STOP.
        val observedState = state()
        // Keep the same-process Binder while the tunnel is alive. It is the
        // authoritative state source shared by UI and Quick Settings, exactly
        // as in 2.0.1. disconnect() releases it after native cleanup completes.
        return observedState
    }

    fun disconnect(): ConnectionState {
        return awaitDisconnect(requestDisconnect())
    }

    internal fun commandRevision(): Long = synchronized(lock) { commandGeneration }

    /** Cancels START/SWITCH immediately; service command generation is authoritative. */
    fun requestDisconnect(): DisconnectRequest = synchronized(lock) {
        val mayOwnTunnel = bindingState != BindingState.UNBOUND ||
            pendingConnectCommand != null || vpnService != null || IDrugVpnService.liveInstance?.hasActiveResources == true
        val request = DisconnectRequest(++commandGeneration)
        pendingConnectCommand = null
        pendingConnectionNonce = null
        pendingPreviousRunningName = null
        detachedState = if (mayOwnTunnel) {
            ConnectionState.DISCONNECTING
        } else {
            ConnectionState.DISCONNECTED
        }
        cachedLastError = null
        dispatchStopLocked()
        request
    }

    /** Waits for native/TUN ownership to end before clearing profile state and unbinding. */
    fun awaitDisconnect(request: DisconnectRequest): ConnectionState {
        val stopped = waitUntilStopped(request)
        if (!stopped) {
            if (!isCurrentCommand(request.generation)) return state()
            throw IllegalStateException("VPN не завершил работу корректно")
        }
        releaseStoppedBinding(request)
        notifyControllerStateChanged()
        return state()
    }

    private fun notifyControllerStateChanged() {
        context.sendBroadcast(Intent(ACTION_TUNNEL_STATE_CHANGED).setPackage(context.packageName))
    }

    fun refreshNotificationSettings() {
        if (state() == ConnectionState.CONNECTED) {
            context.startService(Intent(context, IDrugVpnService::class.java).apply {
                action = IDrugVpnService.ACTION_REFRESH_NOTIFICATION
            })
        }
    }

    private fun prepareConfiguration(config: ProxyConfiguration): ProxyConfiguration {
        // Both cores resolve after the service selects the physical Network.
        // A pre-resolved address can belong to a different Wi-Fi/DNS64 path.
        return config.copy(
            resolvedIP = null,
            chain = config.chain?.map(::prepareConfiguration)
        ).also {
            IDrugDiagnostics.mark(
                "idrug prepared endpoint=${it.connectAddress}:${it.serverPort} " +
                    "realityFp=${it.reality?.fingerprint?.raw ?: "none"}"
            )
        }
    }

    private fun applyEffectiveRoutingMode(
        configuration: ProxyConfiguration,
        controllerCommand: Long
    ): Boolean = synchronized(lock) {
        if (commandGeneration != controllerCommand) return@synchronized false
        val preferences = context.getSharedPreferences(ENGINE_SETTINGS, Context.MODE_PRIVATE)
        val userMode = resolveUserWebsiteRoutingMode(
            storedUserMode = preferences.getString(WebsiteRoutingPreferenceKeys.USER_MODE, null),
            legacyEffectiveMode = preferences.getString(
                WebsiteRoutingPreferenceKeys.EFFECTIVE_MODE,
                null
            )
        )
        if (preferences.getString(WebsiteRoutingPreferenceKeys.USER_MODE, null) !=
            userMode.preferenceValue
        ) {
            preferences.edit()
                .putString(WebsiteRoutingPreferenceKeys.USER_MODE, userMode.preferenceValue)
                .commit()
        }
        val effectiveMode = effectiveWebsiteRoutingMode(
            userMode = userMode,
            serverManaged = configuration.usesServerManagedRouting()
        ).preferenceValue
        if (preferences.getString(WebsiteRoutingPreferenceKeys.EFFECTIVE_MODE, null) != effectiveMode) {
            preferences.edit()
                .putString(WebsiteRoutingPreferenceKeys.EFFECTIVE_MODE, effectiveMode)
                .commit()
        }
        true
    }

    private fun persistProxyServerAddresses(
        config: ProxyConfiguration,
        controllerCommand: Long
    ): Boolean {
        val addresses = linkedSetOf<String>()
        fun collect(current: ProxyConfiguration) {
            addresses += current.serverAddress
            current.resolvedIP?.let(addresses::add)
            current.chain?.forEach(::collect)
        }
        collect(config)
        val values = addresses.filter(String::isNotBlank)
        return synchronized(lock) {
            if (commandGeneration != controllerCommand) return@synchronized false
            context.getSharedPreferences(ENGINE_SETTINGS, Context.MODE_PRIVATE)
                .edit()
                .putString("proxyServerAddresses", json.encodeToString(values))
                .commit()
            vpnService?.updateProxyServerAddresses(values)
            true
        }
    }

    private inner class BindingSession : ServiceConnection {
        var registered = false
        var releaseRequested = false

        override fun onServiceConnected(name: ComponentName?, binder: IBinder?) {
            val localBinder = binder as? IDrugVpnService.LocalBinder
            if (localBinder == null) {
                releaseBinding(this, clearRunningProfile = true)
                return
            }
            val service = localBinder.service
            val accepted = synchronized(lock) {
                if (bindingSession !== this || releaseRequested) {
                    false
                } else {
                    vpnService = service
                    bindingState = BindingState.BOUND
                    if (service.lifecycleState != IDrugVpnService.LifecycleState.IDLE) {
                        detachedState = ConnectionState.DISCONNECTED
                        cachedLastError = null
                    }
                    true
                }
            }
            if (accepted) releaseBindingIfTerminal()
        }

        override fun onServiceDisconnected(name: ComponentName?) {
            val wasCurrent = synchronized(lock) {
                if (bindingSession !== this) {
                    false
                } else {
                    vpnService?.lastError?.let { cachedLastError = it }
                    vpnService = null
                    bindingState = BindingState.BINDING
                    profileStore.runningProfileName = null
                    true
                }
            }
            // Service and engine share this process. A disconnected Binder can
            // no longer be an authoritative live VPN owner.
            if (!wasCurrent) return
        }

        override fun onBindingDied(name: ComponentName?) {
            releaseBinding(this, clearRunningProfile = true)
        }

        override fun onNullBinding(name: ComponentName?) {
            releaseBinding(this, clearRunningProfile = true)
        }
    }

    private fun bindToService(controllerCommand: Long): Boolean {
        val session = synchronized(lock) {
            if (commandGeneration != controllerCommand) return false
            if (bindingState != BindingState.UNBOUND) return true
            BindingSession().also {
                bindingSession = it
                bindingState = BindingState.BINDING
            }
        }
        val bound = runCatching {
            context.bindService(
                Intent(context, IDrugVpnService::class.java),
                session,
                Context.BIND_AUTO_CREATE
            )
        }.getOrDefault(false)
        val unbindLateSession = synchronized(lock) {
            if (!bound) {
                if (bindingSession === session) {
                    bindingSession = null
                    bindingState = BindingState.UNBOUND
                    vpnService = null
                }
                false
            } else {
                session.registered = true
                bindingSession !== session || session.releaseRequested
            }
        }
        if (unbindLateSession) safeUnbind(session)
        return bound
    }

    /** A stopped VPN must not keep its Service, executor and callbacks alive. */
    private fun releaseBinding(
        expected: BindingSession? = null,
        clearRunningProfile: Boolean = false
    ): Boolean {
        val (released, sessionToUnbind) = synchronized(lock) {
            val session = bindingSession ?: return@synchronized false to null
            if (expected != null && session !== expected) return@synchronized false to null
            if (clearRunningProfile) profileStore.runningProfileName = null
            bindingSession = null
            bindingState = BindingState.UNBOUND
            vpnService = null
            session.releaseRequested = true
            true to session.takeIf { it.registered }
        }
        sessionToUnbind?.let(::safeUnbind)
        return released
    }

    private fun safeUnbind(session: BindingSession) {
        runCatching { context.unbindService(session) }
    }

    private fun releaseBindingIfTerminal() {
        val sessionToUnbind = synchronized(lock) {
            val service = vpnService ?: IDrugVpnService.liveInstance ?: return@synchronized null
            if (!mayReleaseTerminalBinding(
                    lifecycleState = service.lifecycleState,
                    hasActiveResources = service.hasActiveResources,
                    hasPendingConnect = pendingConnectCommand != null
                )
            ) return@synchronized null

            cachedLastError = service.lastError
            detachedState = if (cachedLastError != null) {
                ConnectionState.ERROR
            } else {
                ConnectionState.DISCONNECTED
            }
            profileStore.runningProfileName = null
            detachBindingLocked()
        }
        sessionToUnbind?.let(::safeUnbind)
    }

    private fun releaseStoppedBinding(request: DisconnectRequest) {
        val sessionToUnbind = synchronized(lock) {
            if (commandGeneration != request.generation) return@synchronized null
            val service = vpnService ?: IDrugVpnService.liveInstance
            if (service != null && !mayReleaseTerminalBinding(
                    lifecycleState = service.lifecycleState,
                    hasActiveResources = service.hasActiveResources,
                    hasPendingConnect = false
                )
            ) return@synchronized null

            profileStore.runningProfileName = null
            cachedLastError = null
            detachedState = ConnectionState.DISCONNECTED
            detachBindingLocked()
        }
        sessionToUnbind?.let(::safeUnbind)
    }

    private fun detachBindingLocked(): BindingSession? {
        val session = bindingSession ?: return null
        bindingSession = null
        bindingState = BindingState.UNBOUND
        vpnService = null
        session.releaseRequested = true
        return session.takeIf { it.registered }
    }

    private fun beginConnectCommand(): Long = synchronized(lock) {
        pw.idrug.connections.QuickTileOperation.clearFailure()
        (++commandGeneration).also {
            pendingConnectCommand = it
            pendingConnectionNonce = null
            pendingPreviousRunningName = profileStore.runningProfileName
            cachedLastError = null
            detachedState = ConnectionState.CONNECTING
        }
    }

    private fun requestDisconnectIfCurrent(expectedCommand: Long): DisconnectRequest? =
        synchronized(lock) {
            if (commandGeneration != expectedCommand) return@synchronized null
            val request = DisconnectRequest(++commandGeneration)
            pendingConnectCommand = null
            pendingConnectionNonce = null
            pendingPreviousRunningName = null
            detachedState = ConnectionState.DISCONNECTING
            dispatchStopLocked()
            request
        }

    private fun dispatchStopLocked() {
        context.startService(Intent(context, IDrugVpnService::class.java).apply {
            action = IDrugVpnService.ACTION_STOP
        })
    }

    private fun isCurrentCommand(command: Long): Boolean =
        synchronized(lock) { commandGeneration == command }

    private fun waitForStartAcknowledgement(
        expectedConfigurationId: UUID,
        expectedNonce: Long,
        controllerCommand: Long
    ): ConnectionStartWaitDecision {
        val deadline = SystemClock.elapsedRealtime() + TimeUnit.SECONDS.toMillis(40)
        var requestWasAccepted = false
        while (true) {
            val service = synchronized(lock) { vpnService ?: IDrugVpnService.liveInstance }
            val observedNonce = IDrugVpnService.observedRequestedConnectionNonce()
            if (observedNonce == expectedNonce) requestWasAccepted = true
            val running = service != null &&
                pw.idrug.connections.vpn.VpnLifecyclePolicy.isConnectionAcknowledged(
                    isRunning = service.isRunning,
                    expectedNonce = expectedNonce,
                    acknowledgedNonce = service.activeConnectionNonce
                ) &&
                service.activeConfigurationId == expectedConfigurationId
            val decision = connectionStartWaitDecision(
                currentCommand = isCurrentCommand(controllerCommand),
                rejected = IDrugVpnService.connectionCommandRejection(expectedNonce) != null,
                acceptedPreviously = requestWasAccepted,
                expectedNonce = expectedNonce,
                observedNonce = observedNonce,
                acknowledgedRunning = running,
                deferredForNetwork = service?.isAwaitingPhysicalNetwork(expectedConfigurationId, expectedNonce) == true,
                lifecycle = service?.lifecycleState,
                deadlineReached = SystemClock.elapsedRealtime() >= deadline
            )
            if (decision != ConnectionStartWaitDecision.WAIT) return decision
            Thread.sleep(100)
        }
    }

    private fun waitUntilStopped(request: DisconnectRequest): Boolean {
        val deadline = SystemClock.elapsedRealtime() + TimeUnit.SECONDS.toMillis(12)
        while (SystemClock.elapsedRealtime() < deadline) {
            if (!isCurrentCommand(request.generation)) return false
            val (service, currentBindingState) = synchronized(lock) {
                (vpnService ?: IDrugVpnService.liveInstance) to bindingState
            }
            if (service == null) {
                if (currentBindingState == BindingState.UNBOUND) return true
                Thread.sleep(100)
                continue
            }
            val observedState = service.lifecycleState
            if (observedState == IDrugVpnService.LifecycleState.IDLE &&
                !service.hasActiveResources
            ) return true
            Thread.sleep(100)
        }
        return false
    }

    private enum class BindingState { UNBOUND, BINDING, BOUND }

    private companion object {
        const val ENGINE_SETTINGS = IDrugPreferences.ENGINE
        const val ACTION_TUNNEL_STATE_CHANGED =
            "pw.idrug.connections.action.REFRESH_TUNNEL_STATES"
    }
}
