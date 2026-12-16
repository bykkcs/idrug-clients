package pw.idrug.connections.home

import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.os.Build
import android.os.SystemClock
import androidx.core.graphics.drawable.toBitmap
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import java.util.Locale
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.delay
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import pw.idrug.connections.Application.Companion.getAccountRepository
import pw.idrug.connections.Application.Companion.getConnectionRepository
import pw.idrug.connections.Application.Companion.getLatencyTestCoordinator
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.R
import pw.idrug.connections.account.AccountAuthRequiredException
import pw.idrug.connections.account.AccountDeviceApiException
import pw.idrug.connections.account.AccountDeviceRemoval
import pw.idrug.connections.account.AccountDeviceRemovalStatus
import pw.idrug.connections.account.AccountDevicesSnapshot
import pw.idrug.connections.account.AccountSnapshot
import pw.idrug.connections.account.afterRemoval
import pw.idrug.connections.account.canUnlink
import pw.idrug.connections.connection.AppRoutingMode
import pw.idrug.connections.connection.AppRoutingSettings
import pw.idrug.connections.connection.ConnectionState
import pw.idrug.connections.connection.GLOBAL_APP_ROUTING_KEY
import pw.idrug.connections.connection.ProfileSource
import pw.idrug.connections.connection.SubscriptionAutoUpdateScheduler
import pw.idrug.connections.connection.SubscriptionHwidMode
import pw.idrug.connections.connection.SystemTrafficRule
import pw.idrug.connections.connection.SystemTrafficRuleSettings
import pw.idrug.connections.connection.WebsiteRoutingMode
import pw.idrug.connections.connection.WebsiteRoutingPreferenceKeys
import pw.idrug.connections.connection.UserTrafficRule
import pw.idrug.connections.connection.effectiveWebsiteRoutingMode
import pw.idrug.connections.connection.resolveUserWebsiteRoutingMode
import pw.idrug.connections.connection.usesServerManagedRouting
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.network.LatencyResult
import pw.idrug.connections.engine.data.network.subscriptionFailureRetryability
import pw.idrug.connections.engine.data.network.SubscriptionFailure
import pw.idrug.connections.engine.data.network.SubscriptionFailureReason
import pw.idrug.connections.vpn.logging.IDrugDiagnostics
import pw.idrug.connections.storage.IDrugPreferences
import pw.idrug.connections.util.runCatchingPreservingCancellation

enum class DnsProvider(
    val preferenceValue: String,
    val title: String,
    val servers: List<String>
) {
    CLOUDFLARE("cloudflare", "Cloudflare", listOf("1.1.1.1", "1.0.0.1")),
    GOOGLE("google", "Google", listOf("8.8.8.8", "8.8.4.4")),
    ADGUARD("adguard", "AdGuard", listOf("94.140.14.14", "94.140.15.15"));

    companion object {
        fun fromPreference(value: String?): DnsProvider =
            entries.firstOrNull { it.preferenceValue == value } ?: CLOUDFLARE
    }
}

enum class LocationLayoutMode {
    GRID,
    LIST
}

enum class RuntimeApplyPhase {
    IDLE,
    SAVING,
    APPLYING,
    APPLIED,
    NEXT_CONNECTION,
    FAILED
}

data class RuntimeApplyUiState(
    val phase: RuntimeApplyPhase = RuntimeApplyPhase.IDLE,
    val operationLabel: Int = R.string.routing_rules_title,
    val expectedScope: String? = null
)

data class InstalledAppModel(
    val packageName: String,
    val label: String,
    val icon: Bitmap?,
    val systemApp: Boolean = false
)

data class AppRoutingEditorState(
    val locationId: String,
    val locationTitle: String,
    val loading: Boolean = true,
    val saving: Boolean = false,
    val apps: List<InstalledAppModel> = emptyList(),
    val mode: AppRoutingMode = AppRoutingMode.ALL,
    val selectedPackages: Set<String> = emptySet(),
    val searchQuery: String = "",
    val showSelectedOnly: Boolean = false,
    val showSystem: Boolean = false,
    val subscriptionPackages: Set<String>? = null,
    val keepInVpn: Set<String> = emptySet(),
    val extraExclusions: Set<String> = emptySet(),
    val error: String? = null
) {
    val visibleApps: List<InstalledAppModel>
        get() = apps.filter { app ->
            (showSystem || !app.systemApp) && (!showSelectedOnly || app.packageName in selectedPackages) &&
                (searchQuery.isBlank() || app.label.contains(searchQuery, ignoreCase = true) ||
                    app.packageName.contains(searchQuery, ignoreCase = true))
    }

    val recommendedBypassPackages: Set<String>
        get() = AppBypassRecommendations.packagesForPreset(
            apps.filterNot { it.systemApp }.map(InstalledAppModel::packageName),
            AppBypassPreset.ALL_RECOMMENDED
        )

    fun recommendedPackages(preset: AppBypassPreset): Set<String> =
        AppBypassRecommendations.packagesForPreset(
            apps.filterNot { it.systemApp }.map(InstalledAppModel::packageName),
            preset
        )
}

internal enum class ExclusionSource { SUBSCRIPTION, MANUAL }

internal fun AppRoutingEditorState.exclusionSource(pkg: String): ExclusionSource? = when {
    pkg !in selectedPackages -> null
    mode == AppRoutingMode.SUBSCRIPTION && pkg in subscriptionPackages.orEmpty() -> ExclusionSource.SUBSCRIPTION
    mode == AppRoutingMode.SUBSCRIPTION || mode == AppRoutingMode.EXCEPT_SELECTED -> ExclusionSource.MANUAL
    else -> null
}

internal fun AppRoutingEditorState.withSelection(selected: Set<String>): AppRoutingEditorState {
    if (mode != AppRoutingMode.SUBSCRIPTION) return copy(selectedPackages = selected, error = null)
    val defaults = subscriptionPackages.orEmpty()
    val added = selected - selectedPackages
    val removed = selectedPackages - selected
    return copy(
        selectedPackages = selected,
        extraExclusions = (extraExclusions - removed) + (added - defaults),
        keepInVpn = (keepInVpn - added) + removed.intersect(defaults),
        error = null
    )
}

internal fun AppRoutingEditorState.togglePackage(packageName: String): AppRoutingEditorState =
    withSelection(if (packageName in selectedPackages) selectedPackages - packageName else selectedPackages + packageName)

internal fun AppRoutingEditorState.withBypassPreset(
    preset: AppBypassPreset
): AppRoutingEditorState {
    if (loading) return this
    if (mode == AppRoutingMode.SUBSCRIPTION) return withSelection(selectedPackages + recommendedPackages(preset))
    val existingExclusions = selectedPackages.takeIf {
        mode == AppRoutingMode.EXCEPT_SELECTED
    }.orEmpty()
    return copy(
        mode = AppRoutingMode.EXCEPT_SELECTED,
        selectedPackages = existingExclusions + recommendedPackages(preset),
        error = null
    )
}

/**
 * Builds the first frame of the routing editor from the destination's persisted state.
 *
 * Keeping this initializer pure makes route changes atomic: the UI never has to copy the
 * previous destination's mode or package selection while the installed-app list is loading.
 */
internal fun initialRoutingEditorState(
    locationId: String,
    locationTitle: String,
    routing: AppRoutingSettings,
    cachedApps: List<InstalledAppModel>?
): AppRoutingEditorState = AppRoutingEditorState(
    locationId = locationId,
    locationTitle = locationTitle,
    loading = cachedApps == null,
    apps = cachedApps.orEmpty(),
    mode = routing.mode,
    keepInVpn = routing.keepInVpn.toSet(),
    extraExclusions = routing.extraExclusions.toSet(),
    selectedPackages = routing.selectedApplications.toSet()
)

data class ConnectionSettingsUi(
    val blockQuicEnabled: Boolean = false,
    val websiteRoutingMode: WebsiteRoutingMode = WebsiteRoutingMode.SMART,
    val dnsProvider: DnsProvider = DnsProvider.CLOUDFLARE,
    val detailedNotification: Boolean = true,
    val liveUsageChip: Boolean = false,
    val autoUpdateSubscriptions: Boolean = true,
    val subscriptionHwidMode: SubscriptionHwidMode = SubscriptionHwidMode.DEVICE,
    val pushNotifications: Boolean = false,
    val diagnosticLoggingEnabled: Boolean = false,
    val subscriptionRefreshHours: Int = 1,
    val deferSubscriptionsOnLowBattery: Boolean = true,
)

data class LatencySweepUiState(
    val configurationIds: Set<String>,
    val completed: Int = 0,
    val running: Boolean = true,
    val cancelled: Boolean = false
) {
    val total: Int
        get() = configurationIds.size
}

data class AccountUiState(
    val playPaymentAvailable: Boolean = true,
    val paymentVisible: Boolean = false,
    val paymentVisibilityResolved: Boolean = false,
    val loggedIn: Boolean = false,
    val loading: Boolean = false,
    val working: Boolean = false,
    val snapshot: AccountSnapshot? = null,
    val cachedDisplayName: String? = null,
    val devices: AccountDevicesUiState = AccountDevicesUiState(),
    val subscriptionAction: AccountSubscriptionActionUi? = null,
    val error: String? = null
)

data class AccountDevicesUiState(
    val snapshot: AccountDevicesSnapshot? = null,
    val loading: Boolean = false,
    val deletingDeviceIds: Set<String> = emptySet()
)

enum class AccountSubscriptionActionReason {
    DEVICE_LIMIT,
    DEVICE_ID_REQUIRED,
    DEVICE_UNLINKED
}

data class AccountSubscriptionActionUi(
    val reason: AccountSubscriptionActionReason,
    val limit: Int?,
    val used: Int?,
    val retainedConfigurationCount: Int
)

data class ConfigurationEditorState(
    val profileName: String,
    val locationId: String,
    val locationTitle: String,
    val locationEmoji: String,
    val configuration: ProxyConfiguration,
    val subscriptionBacked: Boolean,
    val connected: Boolean,
    val saving: Boolean = false,
    val error: String? = null
)

data class HomeUiState(
    val loading: Boolean = true,
    val connectionHealth: pw.idrug.connections.connection.ConnectionHealthSnapshot = pw.idrug.connections.connection.ConnectionHealthSnapshot(),
    val working: Boolean = false,
    val connectionPreparing: Boolean = false,
    val recoveryStage: pw.idrug.connections.connection.ConnectionRecoveryStage = pw.idrug.connections.connection.ConnectionRecoveryStage.NONE,
    val locationsWorking: Boolean = false,
    val connectionState: ConnectionState = ConnectionState.DISCONNECTED,
    val idrugSubscription: ExternalSubscriptionUi? = null,
    val idrugProtocolSections: List<ProtocolSectionUi> = emptyList(),
    val externalSubscriptions: List<ExternalSubscriptionUi> = emptyList(),
    val manualProtocolSections: List<ProtocolSectionUi> = emptyList(),
    val refreshingSubscriptionIds: Set<String> = emptySet(),
    val selectedLocationId: String? = null,
    val error: String? = null,
    val configurationEditor: ConfigurationEditorState? = null,
    val routingEditor: AppRoutingEditorState? = null,
    val trafficRules: List<UserTrafficRule> = emptyList(),
    val trafficRulesWorking: Boolean = false,
    val trafficRulesError: String? = null,
    val systemTrafficRules: SystemTrafficRuleSettings = SystemTrafficRuleSettings(),
    val runtimeApply: RuntimeApplyUiState = RuntimeApplyUiState(),
    val locationLayoutMode: LocationLayoutMode = LocationLayoutMode.GRID,
    val subscriptionDetailsExpansion: Map<String, Boolean> = emptyMap(),
    val settings: ConnectionSettingsUi = ConnectionSettingsUi(),
    val account: AccountUiState = AccountUiState()
) {
    val protocolSections: List<ProtocolSectionUi>
        get() = idrugProtocolSections + externalSubscriptions.flatMap { it.protocolSections } +
            manualProtocolSections

    val locations: List<ConnectionLocationUi>
        get() = protocolSections.flatMap(ProtocolSectionUi::locations)

    val selectedLocation: ConnectionLocationUi?
        get() = locations.firstOrNull { it.id == selectedLocationId } ?: locations.firstOrNull()

    val connected: Boolean
        get() = connectionState == ConnectionState.CONNECTED

    val connectionCancellable: Boolean
        get() = connectionPreparing || connectionState == ConnectionState.CONNECTING

}

internal fun displayedLatencyResults(
    results: Map<String, LatencyResult>,
    activeTests: Set<String>
): Map<String, LatencyResult> = results + activeTests.associateWith { LatencyResult.Testing }

internal fun encodePersistedLatencyResults(
    results: Map<String, LatencyResult>
): Set<String> = results.mapNotNullTo(mutableSetOf()) { (id, result) ->
    when (result) {
        is LatencyResult.Success -> "$id|success|${result.ms}"
        LatencyResult.Insecure -> "$id|insecure"
        LatencyResult.Failed -> "$id|failed"
        LatencyResult.Testing -> null
    }
}

internal fun decodePersistedLatencyResults(values: Set<String>): Map<String, LatencyResult> =
    values.mapNotNull { value ->
        val fields = value.split('|', limit = 3)
        val id = fields.getOrNull(0)?.takeIf(String::isNotBlank) ?: return@mapNotNull null
        val result = when (fields.getOrNull(1)) {
            "success" -> fields.getOrNull(2)?.toIntOrNull()?.let(LatencyResult::Success)
            "insecure" -> LatencyResult.Insecure
            "failed" -> LatencyResult.Failed
            else -> null
        } ?: return@mapNotNull null
        id to result
    }.toMap()

internal fun subscriptionDetailsExpansionPreferenceKey(subscriptionId: String): String =
    "$SUBSCRIPTION_DETAILS_EXPANSION_PREFIX$subscriptionId"

internal fun decodeSubscriptionDetailsExpansionPreferences(
    values: Map<String, *>
): Map<String, Boolean> = values.mapNotNull { (key, value) ->
    val subscriptionId = key
        .takeIf { it.startsWith(SUBSCRIPTION_DETAILS_EXPANSION_PREFIX) }
        ?.removePrefix(SUBSCRIPTION_DETAILS_EXPANSION_PREFIX)
        ?.takeIf(String::isNotBlank)
        ?: return@mapNotNull null
    val expanded = value as? Boolean ?: return@mapNotNull null
    subscriptionId to expanded
}.toMap()

sealed interface HomeEvent {
    data class OpenExternalUrl(val url: String) : HomeEvent
    data class Message(
        val text: String,
        val tone: AppMessageTone
    ) : HomeEvent
}

class HomeViewModel(application: Application) : AndroidViewModel(application) {
    private val connectionRepository = getConnectionRepository()
    private val accountRepository = getAccountRepository()
    private val latencyTestCoordinator = getLatencyTestCoordinator()
    private val uiPrefs = pw.idrug.connections.storage.EncryptedStringPreferences.accountUi(application)
    private val enginePrefs = application.getSharedPreferences(ENGINE_PREFS, Context.MODE_PRIVATE)
    private val accountSyncCheckpoint = pw.idrug.connections.account.AccountSyncCheckpoint()
    private var refreshJob: Job? = null
    private var refreshRequested = false
    private var accountVisibilityGeneration = 0L
    private var accountRetirementJob: Job? = null
    private var connectionJob: Job? = null
    private var disconnectCleanupJob: Job? = null
    private var accountRefreshJob: Job? = null
    private var accountReferralClaimJob: Job? = null
    private var paymentVisibilityJob: Job? = null
    private val paymentVisibilityRefresh = pw.idrug.connections.play.PaymentVisibilityRefreshPolicy()
    private var paymentJob: Job? = null
    private var awaitingAccountReturn = false
    private var accountRecoveryJob: Job? = null
    private var accountAutoSyncJob: Job? = null
    private val removedDeviceIdsAwaitingSync = mutableSetOf<String>()
    private var playForeground = false
    private var accountDevicesRefreshJob: Job? = null
    private val accountDeviceRemovalJobs = mutableMapOf<String, Job>()
    private var subscriptionAutoRefreshJob: Job? = null
    private var routingLoadJob: Job? = null
    private var runtimeApplyResetJob: Job? = null
    private var installedUserAppsCache: List<InstalledAppModel>? = null
    private var lastAccountRefreshAtMs: Long = 0L
    private var lastSubscriptionEntryRefreshAtMs: Long = 0L

    private val _state = MutableStateFlow(
        HomeUiState(
            locationLayoutMode = readLocationLayoutMode(),
            subscriptionDetailsExpansion = readSubscriptionDetailsExpansion(),
            settings = readSettings(),
            systemTrafficRules = SystemTrafficRuleSettings.read(enginePrefs),
            account = AccountUiState(loggedIn = accountRepository.isLoggedIn)
        )
    )
    val state: StateFlow<HomeUiState> = _state.asStateFlow()
    val latencyState: StateFlow<LatencyTestSnapshot> = latencyTestCoordinator.state

    private val _events = MutableSharedFlow<HomeEvent>(extraBufferCapacity = 4)
    val events: SharedFlow<HomeEvent> = _events.asSharedFlow()

    init {
        if (pw.idrug.connections.BuildConfig.DEBUG) {
            viewModelScope.launch {
                pw.idrug.connections.connection.ConnectionHealth.state.collect { health ->
                    _state.update { it.copy(connectionHealth = health) }
                }
            }
        }
        viewModelScope.launch {
            connectionRepository.userTrafficRules.collect { rules ->
                _state.update { it.copy(trafficRules = rules) }
            }
        }
        viewModelScope.launch {
            latencyTestCoordinator.events.collect { event ->
                when (event) {
                    is LatencyTestEvent.Completed -> _events.emit(
                        HomeEvent.Message(
                            appString(
                                R.string.configuration_test_result,
                                event.working,
                                event.unavailable
                            ),
                            if (event.unavailable == 0) {
                                AppMessageTone.SUCCESS
                            } else {
                                AppMessageTone.WARNING
                            }
                        )
                    )
                    is LatencyTestEvent.Cancelled -> _events.emit(
                        HomeEvent.Message(
                            appString(
                                R.string.configuration_test_cancelled_result,
                                event.completed,
                                event.total
                            ),
                            AppMessageTone.INFO
                        )
                    )
                    LatencyTestEvent.NetworkUnavailable -> _events.emit(
                        HomeEvent.Message(appString(R.string.configuration_probe_network_unavailable), AppMessageTone.WARNING)
                    )
                    LatencyTestEvent.BackgroundStartFailed -> _events.emit(
                        HomeEvent.Message(
                            appString(R.string.configuration_background_test_failed),
                            AppMessageTone.ERROR
                        )
                    )
                }
            }
        }
        refresh()
    }

    fun refresh() {
        if (refreshJob?.isActive == true) {
            refreshRequested = true
            return
        }
        refreshJob = viewModelScope.launch {
            do {
                refreshRequested = false
            val visibilityGeneration = accountVisibilityGeneration
            val snapshot = runCatchingPreservingCancellation {
                withContext(Dispatchers.IO) {
                    val store = connectionRepository.profileStore
                    val account = _state.value.account
                    val cachedSession = if (account.loggedIn && account.snapshot == null) {
                        verifiedCachedAccountSession(
                            accountRepository.token(),
                            uiPrefs.getString(KEY_LAST_ACCOUNT_SESSION_FINGERPRINT, null),
                            uiPrefs.getString(KEY_LAST_ACCOUNT_ID, null),
                            uiPrefs.getString(KEY_LAST_ACCOUNT_SUBSCRIPTION_URL, null),
                            uiPrefs.getString(KEY_LAST_ACCOUNT_DISPLAY_NAME, null)
                        )
                    } else null
                    if (cachedSession != null && visibilityGeneration == accountVisibilityGeneration) {
                        _state.update { current ->
                            if (current.account.loggedIn && current.account.snapshot == null) current.copy(
                                account = current.account.copy(cachedDisplayName = cachedSession.displayName)
                            ) else current
                        }
                    }
                    val visibleAccountId = if (account.loggedIn) account.snapshot?.userId
                        ?: cachedSession?.userId else uiPrefs.getString(KEY_LAST_ACCOUNT_ID, null)
                    val visibleSubscriptionUrl = if (account.loggedIn) account.snapshot?.subscriptionUrl
                        ?: cachedSession?.subscriptionUrl else uiPrefs.getString(KEY_LAST_ACCOUNT_SUBSCRIPTION_URL, null)
                    val groups = connectionRepository.profileNames().mapNotNull { name ->
                        val group = store.readGroup(name) ?: return@mapNotNull null
                        if (group.profiles.isEmpty()) return@mapNotNull null
                        StoredProfileGroup(
                            name = name,
                            profiles = group.profiles,
                            selectedProfile = group.selected,
                            deletable = group.metadata.effectiveSource == ProfileSource.MANUAL,
                            metadata = group.metadata
                        )
                    }.visibleForAccount(visibleAccountId, visibleSubscriptionUrl)
                    val runningName = connectionRepository.controller.runningProfileName
                    val activeId = connectionRepository.controller.activeConfigurationId?.toString()
                    val savedLocation = uiPrefs.getString(KEY_SELECTED_LOCATION, null)
                    val provisional = buildConnectionCollections(
                        groups = groups,
                        selectedLocationId = savedLocation,
                        runningProfileName = runningName,
                        activeConfigurationId = activeId,
                        refreshingSubscriptionIds = _state.value.refreshingSubscriptionIds,
                        locale = currentLocale()
                    )
                    val all = provisional.allProtocolSections.flatMap(ProtocolSectionUi::locations)
                    val selectedLocationId = savedLocation?.takeIf { id -> all.any { it.id == id } }
                        ?: all.firstOrNull { location ->
                            location.profileName == store.lastProfileName &&
                                location.variants.any(ConnectionVariantUi::selected)
                        }?.id
                        ?: all.firstOrNull { location ->
                            location.variants.any {
                                it.configuration.usesServerManagedRouting()
                            }
                        }?.id
                        ?: all.firstOrNull()?.id
                    val collections = if (selectedLocationId == savedLocation) provisional
                        else provisional.withSelectedLocation(selectedLocationId)
                    Triple(collections, selectedLocationId, connectionRepository.controller.state())
                }
            }
            snapshot.onSuccess { (collections, selectedLocationId, connectionState) ->
                if (visibilityGeneration != accountVisibilityGeneration) {
                    refreshRequested = true
                    return@onSuccess
                }
                selectedLocationId?.let(::persistSelectedLocation)
                val locations = collections.allProtocolSections
                    .flatMap(ProtocolSectionUi::locations)
                val liveConfigurationIds = locations
                    .flatMap(ConnectionLocationUi::variants)
                    .map(ConnectionVariantUi::id)
                    .toSet()
                latencyTestCoordinator.retainConfigurations(liveConfigurationIds)
                val selectedLocation = locations.firstOrNull { it.id == selectedLocationId }
                applyEffectiveProxyMode(selectedLocation?.selectedVariant?.configuration)
                // A rejection may arrive while the group snapshot is loading. Read
                // the latest metadata just before publishing, once per profile and
                // off the main thread. StateFlow.update may retry its lambda, so
                // storage reads and JSON decoding must not happen inside it.
                val subscriptionBlocks = withContext(Dispatchers.IO) {
                    locations.map(ConnectionLocationUi::profileName).distinct()
                        .associateWith { name ->
                            connectionRepository.profileStore.loadSubscriptionMetadata(name)
                        }
                }
                _state.update { current ->
                    val editor = current.routingEditor
                    val owner = if (editor?.locationId == GLOBAL_APP_ROUTING_KEY) selectedLocation
                        else locations.firstOrNull { it.id == editor?.locationId }
                    val packages = subscriptionBlocks[owner?.profileName]?.excludedApps?.toSet()
                    val refreshedEditor = if (editor == null || editor.subscriptionPackages == packages) editor
                        else if (editor.mode == AppRoutingMode.SUBSCRIPTION) editor.copy(
                            subscriptionPackages = packages, selectedPackages = (packages.orEmpty() + editor.extraExclusions) - editor.keepInVpn
                        ) else editor.copy(subscriptionPackages = packages)
                    current.copy(
                        routingEditor = refreshedEditor,
                        loading = false,
                        working = connectionJob?.isActive == true ||
                            disconnectCleanupJob?.isActive == true ||
                            connectionState.isTransitioning,
                        idrugProtocolSections = collections.idrugProtocolSections,
                        idrugSubscription = collections.idrugSubscription,
                        externalSubscriptions = collections.externalSubscriptions,
                        manualProtocolSections = collections.manualProtocolSections,
                        selectedLocationId = selectedLocationId,
                        connectionState = connectionState,
                        settings = readSettings(),
                        systemTrafficRules = SystemTrafficRuleSettings.read(enginePrefs),
                        error = connectionRepository.controller.lastError
                            ?.takeIf { connectionState == ConnectionState.ERROR }
                    ).mapLocations { location ->
                        val subscription = subscriptionBlocks[location.profileName]
                        location.copy(
                            deviceLimitBlocked = subscription?.deviceLimitBlocked == true,
                            accountBlockReason = subscription?.accountBlockReason
                        )
                    }
                }
            }.onFailure { failure ->
                if (visibilityGeneration != accountVisibilityGeneration) {
                    refreshRequested = true
                    return@onFailure
                }
                _state.update {
                    it.copy(
                        loading = false,
                        working = connectionJob?.isActive == true ||
                            disconnectCleanupJob?.isActive == true,
                        error = failure.userMessage()
                    )
                }
            }
            refreshTunnelState()
            refreshAccount(silent = true)
            } while (refreshRequested)
        }
    }

    fun refreshTunnelState() {
        val connectionState = connectionRepository.controller.state()
        val runningProfile = connectionRepository.controller.runningProfileName
        val activeConfiguration = connectionRepository.controller.activeConfigurationId?.toString()
        val recoveryStage = connectionRepository.controller.recoverySnapshot.stage
        val displayConfiguration = activeConfiguration.takeIf { connectionState == ConnectionState.CONNECTED }
        val activeLocation = _state.value.locations.firstOrNull { location ->
            location.profileName == runningProfile && location.variants.any { it.id == displayConfiguration }
        }
        activeLocation?.id?.let(::persistSelectedLocation)
        _state.update { current ->
            current.mapLocations { location ->
                location.withRuntimePresentation(
                    displayConfigurationId = displayConfiguration.takeIf { activeLocation != null },
                    activeConfigurationId = activeConfiguration.takeIf { location.profileName == runningProfile },
                    verified = connectionState == ConnectionState.CONNECTED
                )
            }.copy(
                recoveryStage = recoveryStage,
                connectionPreparing = current.connectionPreparing && connectionState != ConnectionState.CONNECTING &&
                    connectionState != ConnectionState.DISCONNECTING && connectionState != ConnectionState.ERROR,
                working = connectionJob?.isActive == true ||
                    disconnectCleanupJob?.isActive == true ||
                    connectionState.isTransitioning,
                connectionState = connectionState,
                selectedLocationId = activeLocation?.id ?: current.selectedLocationId,
                error = connectionRepository.controller.lastError
                    ?.takeIf { connectionState == ConnectionState.ERROR }
            )
        }
    }

    fun selectLocation(locationId: String) {
        val current = _state.value
        if (current.working) return
        if (current.selectedLocationId == locationId) return
        val location = current.locations.firstOrNull { it.id == locationId } ?: return
        if (location.blocked) return
        val profile = location.selectedVariant.configuration
        connectionRepository.selectProfile(location.profileName, profile)
        persistSelectedLocation(locationId)
        applyEffectiveProxyMode(profile)
        _state.update { current ->
            current.mapLocations { item ->
                item.copy(selected = item.id == locationId)
            }.copy(
                selectedLocationId = locationId,
                settings = readSettings()
            )
        }
        if (_state.value.connected) connectSelected()
    }

    fun selectVariant(locationId: String, variantId: String) {
        val current = _state.value
        if (current.working) return
        val location = current.locations.firstOrNull { it.id == locationId } ?: return
        if (location.blocked) return
        val variant = location.variants.firstOrNull { it.id == variantId } ?: return
        if (current.selectedLocationId == locationId && location.selectedVariantId == variantId) return
        connectionRepository.selectProfile(location.profileName, variant.configuration)
        persistSelectedLocation(locationId)
        applyEffectiveProxyMode(variant.configuration)
        _state.update { current ->
            current.mapLocations { item ->
                if (item.id == locationId) {
                    item.copy(
                        selected = true,
                        selectedVariantId = variantId,
                        variants = item.variants.map {
                            it.copy(selected = it.id == variantId)
                        }
                    )
                } else {
                    item.copy(selected = false)
                }
            }.copy(
                selectedLocationId = locationId,
                settings = readSettings()
            )
        }
        if (_state.value.connected) connectSelected()
    }

    fun updateLocationLayoutMode(mode: LocationLayoutMode) {
        uiPrefs.edit().putString(KEY_LOCATION_LAYOUT, mode.name).apply()
        _state.update { it.copy(locationLayoutMode = mode) }
    }

    fun updateSubscriptionDetailsExpansion(subscriptionId: String, expanded: Boolean) {
        if (subscriptionId.isBlank()) return
        val current = _state.value.subscriptionDetailsExpansion[subscriptionId]
        if (current == expanded) return
        uiPrefs.edit()
            .putBoolean(subscriptionDetailsExpansionPreferenceKey(subscriptionId), expanded)
            .apply()
        _state.update { state ->
            state.copy(
                subscriptionDetailsExpansion =
                    state.subscriptionDetailsExpansion + (subscriptionId to expanded)
            )
        }
    }

    fun testConfiguration(configurationId: String) {
        val configuration = _state.value.locations
            .asSequence()
            .filterNot { it.blocked }
            .flatMap { it.variants.asSequence() }
            .firstOrNull { it.id == configurationId }
            ?.configuration
            ?: return
        latencyTestCoordinator.testConfiguration(configuration)
    }

    fun testAllConfigurations() {
        val configurations = _state.value.locations
            .filterNot { it.blocked }
            .flatMap(ConnectionLocationUi::variants)
            .map(ConnectionVariantUi::configuration)
            .distinctBy { it.id }
        latencyTestCoordinator.testAll(configurations)
    }

    fun cancelLatencyTests() {
        latencyTestCoordinator.cancelAll()
    }

    fun deleteLocation(locationId: String) {
        val current = _state.value
        if (current.working || current.locationsWorking) return
        val location = current.locations.firstOrNull { it.id == locationId } ?: return
        viewModelScope.launch {
            _state.update { it.copy(locationsWorking = true, error = null) }
            runCatchingPreservingCancellation {
                withContext(Dispatchers.IO) {
                    connectionRepository.deleteManual(location.profileName)
                }
            }.onSuccess {
                if (_state.value.selectedLocationId == locationId) {
                    uiPrefs.edit().remove(KEY_SELECTED_LOCATION).apply()
                }
                _events.emit(HomeEvent.Message(appString(R.string.error_connection_deleted), AppMessageTone.SUCCESS))
            }.onFailure { failure ->
                _state.update { it.copy(error = failure.userMessage()) }
            }
            _state.update { it.copy(locationsWorking = false) }
            refresh()
        }
    }

    fun toggleSelected() {
        val current = _state.value
        if (current.connectionCancellable) {
            if (disconnectCleanupJob?.isActive == true) return
            // Invalidate the controller revision before cancelling preparation.
            // Even a late blocking download cannot dispatch the old START.
            val request = connectionRepository.controller.requestDisconnect()
            connectionJob?.cancel()
            _state.update { it.copy(working = true, connectionPreparing = false,
                connectionState = connectionRepository.controller.state(), error = null) }
            disconnectCleanupJob = viewModelScope.launch {
                try {
                    withContext(Dispatchers.IO) {
                        connectionRepository.controller.awaitDisconnect(request)
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (failure: Exception) {
                    _state.update { it.copy(error = failure.userMessage()) }
                } finally {
                    val observed = connectionRepository.controller.state()
                    _state.update { it.copy(working = observed.isTransitioning,
                        connectionPreparing = false, connectionState = observed) }
                    refresh()
                }
            }
            return
        }
        if (current.working) return
        if (current.connected) disconnect() else connectSelected()
    }

    private fun connectSelected() {
        val selected = _state.value.selectedLocation ?: return
        if (connectionRepository.profileStore.profileMetadata(selected.profileName)
                ?.effectiveSource == ProfileSource.IDRUG_ACCOUNT &&
            !accountRepository.isLoggedIn) {
            _events.tryEmit(HomeEvent.Message(
                appString(R.string.saved_subscription_access_blocked), AppMessageTone.WARNING))
            retireLoggedOutAccountSubscriptions()
            return
        }
        if (connectionRepository.profileStore.isConnectionBlocked(selected.profileName)) {
            val message = when {
                selected.deviceLimitBlocked -> R.string.subscription_device_limit_blocked
                selected.accountBlockReason != null -> R.string.saved_subscription_access_blocked
                else -> R.string.subscription_device_limit_blocked
            }
            _events.tryEmit(HomeEvent.Message(appString(message), AppMessageTone.WARNING))
            refresh()
            return
        }
        val variant = selected.selectedVariant
        val effectiveMode = applyEffectiveProxyMode(variant.configuration)
        if (_state.value.working || connectionJob?.isActive == true) return
        val expectedGeneration = connectionRepository.controller.commandRevision()
        _state.update { it.copy(working = true, connectionPreparing = true, error = null) }
        lateinit var operation: Job
        operation = viewModelScope.launch(start = kotlinx.coroutines.CoroutineStart.LAZY) {
            try {
                runCatchingPreservingCancellation {
                    withContext(Dispatchers.IO) {
                        if (variant.configuration.fullProfile?.hasRoutingRules != true && effectiveMode == WebsiteRoutingMode.SMART) {
                            connectionRepository.prepareSmartRouting()
                        }
                        kotlinx.coroutines.currentCoroutineContext().ensureActive()
                        val routing = connectionRepository.profileStore.loadRoutingSettings(
                            selected.routingKey, selected.profileName)
                        connectionRepository.controller.connect(
                            profileName = selected.profileName,
                            configuration = variant.configuration,
                            routing = routing,
                            expectedGeneration = expectedGeneration
                        )
                    }
                }.onFailure { failure ->
                    _state.update { it.copy(error = failure.userMessage()) }
                }
            } finally {
                if (connectionJob === operation) {
                    connectionJob = null
                    val observed = connectionRepository.controller.state()
                    _state.update { it.copy(
                        working = disconnectCleanupJob?.isActive == true || observed.isTransitioning,
                        connectionPreparing = false, connectionState = observed) }
                    refresh()
                }
            }
        }
        connectionJob = operation
        operation.start()
    }

    private fun disconnect() {
        if (connectionJob?.isActive == true) return
        _state.update { it.copy(working = true, error = null) }
        connectionJob = viewModelScope.launch {
            runCatchingPreservingCancellation {
                withContext(Dispatchers.IO) { connectionRepository.controller.disconnect() }
            }.onFailure { failure ->
                _state.update { it.copy(error = failure.userMessage()) }
            }
            val observedState = connectionRepository.controller.state()
            _state.update {
                it.copy(
                    working = disconnectCleanupJob?.isActive == true ||
                        observedState.isTransitioning,
                    connectionState = observedState
                )
            }
            refresh()
        }
    }

    fun dismissError() {
        _state.update { it.copy(error = null) }
    }

    fun refreshExternalSubscription(subscriptionId: String) {
        val current = _state.value
        if (current.locationsWorking || subscriptionId in current.refreshingSubscriptionIds) return
        if (current.externalSubscriptions.none { it.id == subscriptionId }) return
        viewModelScope.launch {
            _state.update {
                it.copy(
                    refreshingSubscriptionIds = it.refreshingSubscriptionIds + subscriptionId,
                    externalSubscriptions = it.externalSubscriptions.map { subscription ->
                        if (subscription.id == subscriptionId) subscription.copy(refreshing = true) else subscription
                    }
                )
            }
            runCatchingPreservingCancellation {
                withContext(Dispatchers.IO) {
                    connectionRepository.refreshSubscription(subscriptionId)
                }
            }.onSuccess { result ->
                _events.emit(HomeEvent.Message(appString(R.string.subscription_updated_count, result.profileCount), AppMessageTone.SUCCESS))
            }.onFailure { failure ->
                _events.emit(HomeEvent.Message(failure.userMessage(), AppMessageTone.ERROR))
            }
            _state.update {
                it.copy(
                    refreshingSubscriptionIds = it.refreshingSubscriptionIds - subscriptionId,
                    externalSubscriptions = it.externalSubscriptions.map { subscription ->
                        if (subscription.id == subscriptionId) subscription.copy(refreshing = false) else subscription
                    }
                )
            }
            refresh()
        }
    }

    fun refreshExternalSubscriptionsOnEntry(force: Boolean = false) {
        if (!_state.value.settings.autoUpdateSubscriptions) return
        if (subscriptionAutoRefreshJob?.isActive == true) return
        val now = SystemClock.elapsedRealtime()
        if (
            !force &&
            lastSubscriptionEntryRefreshAtMs != 0L &&
            now - lastSubscriptionEntryRefreshAtMs < ENTRY_REFRESH_GUARD_MS
        ) return
        lastSubscriptionEntryRefreshAtMs = now

        subscriptionAutoRefreshJob = viewModelScope.launch {
            if (shouldDeferAutomaticSubscriptionRefresh()) return@launch
            val subscriptionIds = withContext(Dispatchers.IO) {
                connectionRepository.externalSubscriptionsDueForAutomaticRefresh()
            }.filterNot { it in _state.value.refreshingSubscriptionIds }
            if (subscriptionIds.isEmpty()) return@launch

            _state.update { current ->
                current.copy(
                    refreshingSubscriptionIds = current.refreshingSubscriptionIds + subscriptionIds,
                    externalSubscriptions = current.externalSubscriptions.map { subscription ->
                        if (subscription.id in subscriptionIds) {
                            subscription.copy(refreshing = true)
                        } else {
                            subscription
                        }
                    }
                )
            }
            try {
                subscriptionIds.forEach { subscriptionId ->
                    runCatchingPreservingCancellation {
                        connectionRepository.refreshSubscriptionIfDue(subscriptionId)
                    }
                }
            } finally {
                _state.update { current ->
                    current.copy(
                        refreshingSubscriptionIds =
                            current.refreshingSubscriptionIds - subscriptionIds,
                        externalSubscriptions = current.externalSubscriptions.map { subscription ->
                            if (subscription.id in subscriptionIds) {
                                subscription.copy(refreshing = false)
                            } else {
                                subscription
                            }
                        }
                    )
                }
                refreshJob?.join()
                refresh()
            }
        }
    }

    fun renameExternalSubscription(subscriptionId: String, title: String) {
        if (_state.value.locationsWorking) return
        viewModelScope.launch {
            runCatchingPreservingCancellation {
                withContext(Dispatchers.IO) {
                    connectionRepository.renameSubscription(subscriptionId, title)
                }
            }.onFailure { failure ->
                _events.emit(HomeEvent.Message(failure.userMessage(), AppMessageTone.ERROR))
            }
            refresh()
        }
    }

    fun changeExternalSubscriptionUrl(subscriptionId: String, url: String) {
        if (_state.value.locationsWorking) return
        viewModelScope.launch {
            runCatchingPreservingCancellation {
                withContext(Dispatchers.IO) {
                    connectionRepository.changeSubscriptionUrl(subscriptionId, url)
                }
            }.onSuccess {
                refreshExternalSubscription(subscriptionId)
            }.onFailure { failure ->
                _events.emit(HomeEvent.Message(failure.userMessage(), AppMessageTone.ERROR))
            }
            refresh()
        }
    }

    fun deleteExternalSubscription(subscriptionId: String) {
        if (_state.value.locationsWorking) return
        viewModelScope.launch {
            _state.update { it.copy(locationsWorking = true, error = null) }
            runCatchingPreservingCancellation {
                withContext(Dispatchers.IO) { connectionRepository.delete(subscriptionId) }
            }.onSuccess {
                if (_state.value.selectedLocationId?.startsWith("$subscriptionId::") == true) {
                    uiPrefs.edit().remove(KEY_SELECTED_LOCATION).apply()
                }
                _events.emit(HomeEvent.Message(appString(R.string.subscription_deleted), AppMessageTone.SUCCESS))
            }.onFailure { failure ->
                _events.emit(HomeEvent.Message(failure.userMessage(), AppMessageTone.ERROR))
            }
            _state.update { it.copy(locationsWorking = false) }
            refresh()
        }
    }

    fun openConfigurationEditor(locationId: String) {
        val current = _state.value
        if (current.connectionState.isTransitioning) return
        val location = current.locations.firstOrNull { it.id == locationId } ?: return
        if (location.selectedVariant.configuration.fullProfile != null) {
            _events.tryEmit(HomeEvent.Message(appString(R.string.full_profile_managed), AppMessageTone.INFO))
            return
        }
        val source = connectionRepository.profileStore.profileMetadata(location.profileName)?.effectiveSource
        _state.update {
            it.copy(
                configurationEditor = ConfigurationEditorState(
                    profileName = location.profileName,
                    locationId = location.id,
                    locationTitle = location.title,
                    locationEmoji = location.emoji,
                    configuration = location.selectedVariant.configuration,
                    subscriptionBacked = source == ProfileSource.IDRUG_ACCOUNT ||
                        source == ProfileSource.EXTERNAL_SUBSCRIPTION,
                    connected = location.connected
                )
            )
        }
    }

    fun dismissConfigurationEditor() {
        _state.update { it.copy(configurationEditor = null) }
    }

    fun saveConfiguration(configuration: ProxyConfiguration) {
        val editor = _state.value.configurationEditor ?: return
        if (_state.value.connectionState.isTransitioning || editor.saving) return
        viewModelScope.launch {
            _state.update { it.copy(configurationEditor = it.configurationEditor?.copy(saving = true)) }
            runCatchingPreservingCancellation {
                withContext(Dispatchers.IO) {
                    connectionRepository.updateConfiguration(editor.profileName, configuration)
                }
            }.onSuccess { updated ->
                if (updated) {
                    _events.emit(
                        HomeEvent.Message(
                            if (editor.connected) {
                                appString(R.string.configuration_reconnect_warning)
                            } else {
                                appString(R.string.configuration_saved)
                            },
                            if (editor.connected) {
                                AppMessageTone.WARNING
                            } else {
                                AppMessageTone.SUCCESS
                            }
                        )
                    )
                    _state.update { it.copy(configurationEditor = null) }
                    refresh()
                } else {
                    _state.update {
                        it.copy(configurationEditor = it.configurationEditor?.copy(
                            saving = false,
                            error = appString(R.string.configuration_unavailable)
                        ))
                    }
                }
            }.onFailure { failure ->
                _state.update {
                    it.copy(configurationEditor = it.configurationEditor?.copy(
                        saving = false,
                        error = failure.userMessage()
                    ))
                }
            }
        }
    }

    suspend fun addLocation(raw: String): Result<Int> {
        if (_state.value.locationsWorking) {
            return Result.failure(IllegalStateException(appString(R.string.error_operation_in_progress)))
        }
        _state.update { it.copy(locationsWorking = true, error = null) }
        val result = runCatchingPreservingCancellation {
            connectionRepository.import(raw).profileCount
        }.onSuccess {
            refresh()
        }.also {
            _state.update { current -> current.copy(locationsWorking = false) }
        }
        return result.exceptionOrNull()?.let { failure ->
            Result.failure(IllegalStateException(failure.userMessage()))
        } ?: result
    }

    fun loadRoutingEditor(locationId: String? = GLOBAL_APP_ROUTING_KEY) {
        val global = locationId == GLOBAL_APP_ROUTING_KEY
        val location = _state.value.locations.firstOrNull { it.id == locationId }
        if (!global && location == null) return
        val editorId = if (global) GLOBAL_APP_ROUTING_KEY else requireNotNull(location).id
        val editorTitle = if (global) {
            appString(R.string.routing_all_connections)
        } else {
            requireNotNull(location).title
        }
        routingLoadJob?.cancel()
        // Routing lives in SharedPreferences and is already memory-backed. Read it before
        // publishing the new editor so a route change never renders the previous route's
        // mode/selection for a frame. The comparatively expensive package scan stays async.
        val owner = if (global) _state.value.selectedLocation else location
        val routing = connectionRepository.profileStore.loadRoutingSettings(
            owner?.routingKey ?: GLOBAL_APP_ROUTING_KEY,
            owner?.profileName
        )
        val subscriptionPackages = owner?.let {
            connectionRepository.profileStore.loadSubscriptionMetadata(it.profileName)?.excludedApps?.toSet()
        }
        _state.update { current ->
            current.copy(
                routingEditor = initialRoutingEditorState(
                    locationId = editorId,
                    locationTitle = editorTitle,
                    routing = routing,
                    cachedApps = installedUserAppsCache
                ).copy(subscriptionPackages = subscriptionPackages)
            )
        }
        if (installedUserAppsCache != null) return
        routingLoadJob = viewModelScope.launch {
            try {
                val apps = withContext(Dispatchers.IO) {
                    loadInstalledUserApps().also { installedUserAppsCache = it }
                }
                _state.update { current ->
                    val editor = current.routingEditor
                    if (editor?.locationId != editorId) {
                        current
                    } else {
                        current.copy(
                            routingEditor = editor.copy(
                                loading = false,
                                apps = apps,
                                error = null
                            )
                        )
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Exception) {
                _state.update { current ->
                    val editor = current.routingEditor
                    if (editor?.locationId != editorId) {
                        current
                    } else {
                        current.copy(
                            routingEditor = editor.copy(
                                loading = false,
                                error = failure.userMessage()
                            )
                        )
                    }
                }
            }
        }
    }

    private fun editAppRouting(change: (AppRoutingEditorState) -> AppRoutingEditorState) {
        val before = _state.value.routingEditor ?: return
        if (before.loading || before.saving) return
        val after = change(before)
        if (after == before) return
        _state.update { it.copy(routingEditor = after) }
        if (after.mode == AppRoutingMode.SUBSCRIPTION) saveRouting()
    }

    fun updateRoutingMode(mode: AppRoutingMode) = editAppRouting { editor ->
        val packages = when {
            mode == AppRoutingMode.SUBSCRIPTION -> (editor.subscriptionPackages.orEmpty() + editor.extraExclusions) - editor.keepInVpn
            editor.mode == AppRoutingMode.SUBSCRIPTION && mode == AppRoutingMode.ONLY_SELECTED -> emptySet()
            else -> editor.selectedPackages
        }
        editor.copy(mode = mode, selectedPackages = packages, error = null)
    }

    fun updateRoutingSearch(query: String) {
        _state.update {
            val editor = it.routingEditor?.takeUnless { editor -> editor.loading }
                ?: return@update it
            it.copy(routingEditor = editor.copy(searchQuery = query))
        }
    }

    fun showSystemApps(show: Boolean) {
        _state.update { it.copy(routingEditor = it.routingEditor?.copy(showSystem = show)) }
    }

    fun setRoutingSelectedFilter(enabled: Boolean) {
        _state.update {
            val editor = it.routingEditor?.takeUnless { editor -> editor.loading }
                ?: return@update it
            it.copy(routingEditor = editor.copy(showSelectedOnly = enabled))
        }
    }

    fun toggleRoutingApp(packageName: String) = editAppRouting { it.togglePackage(packageName) }

    fun clearRoutingSelection() = editAppRouting { editor ->
        val retained = if (editor.mode == AppRoutingMode.SUBSCRIPTION) {
            editor.selectedPackages - editor.apps.map { it.packageName }.toSet()
        } else emptySet()
        editor.withSelection(retained)
    }

    fun selectAllVisibleRoutingApps() = editAppRouting { editor ->
        editor.withSelection(editor.selectedPackages + editor.visibleApps.map { it.packageName })
    }

    fun applyRoutingBypassPreset(preset: AppBypassPreset) =
        editAppRouting { it.withBypassPreset(preset) }

    fun upsertTrafficRule(rule: UserTrafficRule) {
        if (_state.value.trafficRulesWorking) return
        beginRuntimeApply(R.string.routing_user_rules_label, RUNTIME_SCOPE_ROUTING)
        viewModelScope.launch {
            runCatchingPreservingCancellation {
                connectionRepository.upsertUserTrafficRule(rule)
            }.onSuccess {
                completeRuntimePersistence()
            }.onFailure { failure ->
                failRuntimeApply(failure.userMessage())
            }
        }
    }

    fun setTrafficRuleEnabled(id: String, enabled: Boolean) {
        if (_state.value.trafficRulesWorking) return
        beginRuntimeApply(R.string.routing_user_rules_label, RUNTIME_SCOPE_ROUTING)
        viewModelScope.launch {
            runCatchingPreservingCancellation {
                connectionRepository.setUserTrafficRuleEnabled(id, enabled)
            }.onSuccess {
                completeRuntimePersistence()
            }.onFailure { failure ->
                failRuntimeApply(failure.userMessage())
            }
        }
    }

    fun deleteTrafficRule(id: String) {
        if (_state.value.trafficRulesWorking) return
        beginRuntimeApply(R.string.routing_user_rules_label, RUNTIME_SCOPE_ROUTING)
        viewModelScope.launch {
            runCatchingPreservingCancellation {
                connectionRepository.deleteUserTrafficRule(id)
            }.onSuccess {
                completeRuntimePersistence()
            }.onFailure { failure ->
                failRuntimeApply(failure.userMessage())
            }
        }
    }

    fun moveTrafficRule(id: String, offset: Int) {
        if (_state.value.trafficRulesWorking) return
        beginRuntimeApply(R.string.routing_user_rules_label, RUNTIME_SCOPE_ROUTING)
        viewModelScope.launch {
            runCatchingPreservingCancellation {
                connectionRepository.moveUserTrafficRule(id, offset)
            }.onSuccess {
                completeRuntimePersistence()
            }.onFailure { failure ->
                failRuntimeApply(failure.userMessage())
            }
        }
    }

    fun replaceTrafficRules(rules: List<UserTrafficRule>) {
        if (_state.value.trafficRulesWorking) return
        beginRuntimeApply(R.string.routing_user_rules_label, RUNTIME_SCOPE_ROUTING)
        viewModelScope.launch {
            runCatchingPreservingCancellation {
                connectionRepository.replaceUserTrafficRules(rules)
            }.onSuccess {
                completeRuntimePersistence()
            }.onFailure { failure ->
                failRuntimeApply(failure.userMessage())
            }
        }
    }

    fun updateSystemTrafficRule(rule: SystemTrafficRule, enabled: Boolean) {
        if (_state.value.trafficRulesWorking) return
        beginRuntimeApply(
            operationLabel = rule.operationLabelResource(),
            scope = if (rule == SystemTrafficRule.BLOCK_ADS) {
                RUNTIME_SCOPE_ROUTING
            } else {
                RUNTIME_SCOPE_SETTINGS
            }
        )
        viewModelScope.launch {
            runCatchingPreservingCancellation {
                connectionRepository.updateSystemTrafficRule(rule, enabled)
            }.onSuccess {
                _state.update {
                    it.copy(systemTrafficRules = SystemTrafficRuleSettings.read(enginePrefs))
                }
                completeRuntimePersistence()
            }.onFailure { failure ->
                failRuntimeApply(failure.userMessage())
            }
        }
    }

    private fun beginRuntimeApply(operationLabel: Int, scope: String) {
        runtimeApplyResetJob?.cancel()
        _state.update {
            it.copy(
                trafficRulesWorking = true,
                trafficRulesError = null,
                runtimeApply = RuntimeApplyUiState(
                    phase = RuntimeApplyPhase.SAVING,
                    operationLabel = operationLabel,
                    expectedScope = scope
                )
            )
        }
    }

    private fun completeRuntimePersistence() {
        _state.update { current ->
            if (current.runtimeApply.phase in setOf(RuntimeApplyPhase.APPLIED, RuntimeApplyPhase.FAILED)) {
                current.copy(trafficRulesWorking = false)
            } else if (current.connected) {
                current.copy(
                    runtimeApply = current.runtimeApply.copy(
                        phase = RuntimeApplyPhase.APPLYING
                    )
                )
            } else {
                current.copy(
                    trafficRulesWorking = false,
                    runtimeApply = current.runtimeApply.copy(
                        phase = RuntimeApplyPhase.NEXT_CONNECTION
                    )
                )
            }
        }
        scheduleRuntimeApplyReset(_state.value.runtimeApply.phase)
    }

    private fun failRuntimeApply(message: String) {
        _state.update {
            it.copy(
                trafficRulesWorking = false,
                trafficRulesError = message,
                runtimeApply = it.runtimeApply.copy(phase = RuntimeApplyPhase.FAILED)
            )
        }
    }

    fun onRuntimeSettingsApplied(scope: String?, success: Boolean) {
        val pending = _state.value.runtimeApply
        if (
            pending.phase != RuntimeApplyPhase.SAVING &&
            pending.phase != RuntimeApplyPhase.APPLYING
        ) return
        if (scope != pending.expectedScope) return
        _state.update {
            it.copy(
                trafficRulesWorking = false,
                runtimeApply = it.runtimeApply.copy(
                    phase = if (success) {
                        RuntimeApplyPhase.APPLIED
                    } else {
                        RuntimeApplyPhase.FAILED
                    }
                )
            )
        }
        _events.tryEmit(
            HomeEvent.Message(
                appString(
                    if (success) {
                        R.string.runtime_apply_success
                    } else {
                        R.string.runtime_apply_failed
                    }
                ),
                if (success) AppMessageTone.SUCCESS else AppMessageTone.ERROR
            )
        )
        if (success) scheduleRuntimeApplyReset(RuntimeApplyPhase.APPLIED)
    }

    private fun scheduleRuntimeApplyReset(phase: RuntimeApplyPhase) {
        val visibleMillis = when (phase) {
            RuntimeApplyPhase.APPLYING -> 45_000L
            RuntimeApplyPhase.APPLIED -> RUNTIME_APPLIED_VISIBLE_MILLIS
            RuntimeApplyPhase.NEXT_CONNECTION -> RUNTIME_NEXT_CONNECTION_VISIBLE_MILLIS
            else -> return
        }
        runtimeApplyResetJob?.cancel()
        runtimeApplyResetJob = viewModelScope.launch {
            delay(visibleMillis)
            _state.update { current ->
                if (current.runtimeApply.phase == phase) {
                    if (phase == RuntimeApplyPhase.APPLYING) current.copy(trafficRulesWorking = false,
                        runtimeApply = current.runtimeApply.copy(phase = RuntimeApplyPhase.FAILED))
                    else current.copy(runtimeApply = RuntimeApplyUiState())
                } else {
                    current
                }
            }
        }
    }

    fun saveRouting() {
        val editor = _state.value.routingEditor ?: return
        if (editor.loading) return
        val global = editor.locationId == GLOBAL_APP_ROUTING_KEY
        val location = _state.value.locations.firstOrNull { it.id == editor.locationId }
        if (!global && location == null) return
        if (editor.mode == AppRoutingMode.ONLY_SELECTED && editor.selectedPackages.isEmpty()) {
            _state.update {
                it.copy(
                    routingEditor = it.routingEditor?.copy(
                        error = appString(R.string.routing_select_one_or_all)
                    )
                )
            }
            return
        }
        _state.update {
            it.copy(routingEditor = it.routingEditor?.copy(saving = true, error = null))
        }
        val expectedConnectionGeneration = connectionRepository.controller.commandRevision()
        viewModelScope.launch {
            runCatchingPreservingCancellation {
                withContext(Dispatchers.IO) {
                    val settings = AppRoutingSettings(
                        mode = editor.mode,
                        keepInVpn = editor.keepInVpn.sorted(),
                        extraExclusions = editor.extraExclusions.sorted(),
                        selectedApplications = if (editor.mode == AppRoutingMode.SUBSCRIPTION) emptyList()
                            else editor.selectedPackages.sorted()
                    )
                    if (global) {
                        connectionRepository.profileStore.saveRoutingSettingsForAll(
                            _state.value.locations.map(ConnectionLocationUi::routingKey),
                            settings
                        )
                    } else {
                        connectionRepository.profileStore.saveRoutingSettings(
                            requireNotNull(location).routingKey,
                            settings
                        )
                    }
                    val connectedLocation = if (global) {
                        _state.value.locations.firstOrNull(ConnectionLocationUi::connected)
                    } else {
                        location?.takeIf(ConnectionLocationUi::connected)
                    }
                    val appliedToActiveTunnel =
                        _state.value.connected && connectedLocation != null
                    if (appliedToActiveTunnel) {
                        val activeLocation = requireNotNull(connectedLocation)
                        if (applyEffectiveProxyMode(
                                activeLocation.selectedVariant.configuration
                            ) ==
                            WebsiteRoutingMode.SMART && activeLocation.selectedVariant.configuration.fullProfile?.hasRoutingRules != true
                        ) {
                            connectionRepository.prepareSmartRouting()
                        }
                        kotlinx.coroutines.currentCoroutineContext().ensureActive()
                        val applied = connectionRepository.controller.connect(
                            profileName = activeLocation.profileName,
                            configuration = activeLocation.selectedVariant.configuration,
                            routing = connectionRepository.profileStore.loadRoutingSettings(
                                activeLocation.routingKey, activeLocation.profileName),
                            expectedGeneration = expectedConnectionGeneration
                        )
                        check(applied == ConnectionState.CONNECTED) { appString(R.string.runtime_apply_failed) }
                    }
                    appliedToActiveTunnel
                }
            }.onSuccess { appliedToActiveTunnel ->
                _events.tryEmit(
                    HomeEvent.Message(
                        appString(
                            if (appliedToActiveTunnel) {
                                R.string.routing_applied_active
                            } else {
                                R.string.routing_saved_next_connection
                            }
                        ),
                        AppMessageTone.SUCCESS
                    )
                )
                refreshTunnelState()
            }.onFailure { failure ->
                _state.update { current ->
                    val active = current.routingEditor
                    if (active?.locationId != editor.locationId) current else current.copy(
                        routingEditor = active.copy(error = failure.userMessage())
                    )
                }
            }
            _state.update { current ->
                val active = current.routingEditor
                if (active?.locationId != editor.locationId) current else current.copy(
                    routingEditor = active.copy(saving = false)
                )
            }
        }
    }

    fun refreshAccount(silent: Boolean = false) {
        if (!accountRepository.isLoggedIn) {
            lastAccountRefreshAtMs = 0L
            _state.update { it.copy(account = AccountUiState(loggedIn = false)) }
            retireLoggedOutAccountSubscriptions()
            return
        }
        val accountIsFresh = _state.value.account.snapshot != null &&
            SystemClock.elapsedRealtime() - lastAccountRefreshAtMs < ACCOUNT_REFRESH_TTL_MS
        if (silent && accountIsFresh) {
            refreshPaymentVisibility()
            _state.value.account.snapshot?.let(::maybeAutoSyncAccount)
            return
        }
        if (accountRefreshJob?.isActive == true) return
        if (!silent) {
            _state.update {
                it.copy(account = it.account.copy(loggedIn = true, loading = true, error = null))
            }
        }
        accountRefreshJob = viewModelScope.launch {
            val thisJob = coroutineContext[Job]
            try {
                val requestedSession = withContext(Dispatchers.IO) { accountRepository.session() }
                runCatchingPreservingCancellation {
                    accountRepository.loadAccount()
                }
                    .onSuccess { account ->
                        if (requestedSession == null || !accountRepository.isCurrentSession(requestedSession)) return@onSuccess
                        val previousAccountId = _state.value.account.snapshot?.userId
                        val previousSubscriptionUrl = _state.value.account.snapshot?.subscriptionUrl
                        withContext(Dispatchers.IO) { uiPrefs.edit()
                            .putString(KEY_LAST_ACCOUNT_ID, account.userId)
                            .putString(KEY_LAST_ACCOUNT_SUBSCRIPTION_URL, account.subscriptionUrl)
                            .putString(KEY_LAST_ACCOUNT_DISPLAY_NAME, account.displayName)
                            .putString(KEY_LAST_ACCOUNT_SESSION_FINGERPRINT, accountRepository.token()?.let(::accountSessionFingerprint))
                            .apply() }
                        if (!accountRepository.isCurrentSession(requestedSession)) return@onSuccess
                        runCatchingPreservingCancellation {
                            connectionRepository.reconcileAccountSubscriptionAccess(
                                account.userId,
                                account.subscriptionUrl,
                                signedIn = true,
                                active = account.subscriptionActive
                            )
                        }.onSuccess { changed ->
                            if (changed) refresh()
                        }.onFailure { failure ->
                            _state.update { it.copy(error = failure.userMessage()) }
                        }
                        lastAccountRefreshAtMs = SystemClock.elapsedRealtime()
                        _state.update {
                            it.copy(
                                account = it.account.copy(
                                    loggedIn = true,
                                    loading = false,
                                    snapshot = account,
                                    cachedDisplayName = account.displayName,
                                    error = null
                                )
                            )
                        }
                        if (previousAccountId != account.userId ||
                            previousSubscriptionUrl != account.subscriptionUrl) {
                            accountVisibilityGeneration++
                        }
                        refreshAccountDevices(silent = true)
                        if (previousAccountId != account.userId ||
                            previousSubscriptionUrl != account.subscriptionUrl) refresh()
                        maybeAutoSyncAccount(account)
                        refreshPaymentVisibility()
                        if (accountReferralClaimJob?.isActive != true) {
                            accountReferralClaimJob = viewModelScope.launch(Dispatchers.IO) {
                                runCatchingPreservingCancellation { accountRepository.claimPendingReferral() }
                            }
                        }
                    }
                    .onFailure { failure ->
                        if (failure is AccountAuthRequiredException) {
                            expireAccountSession()
                        } else {
                            _state.update {
                                it.copy(
                                    account = it.account.copy(
                                        loading = false,
                                        error = failure.userMessage()
                                    )
                                )
                            }
                        }
                    }
            } finally {
                // A cancelled request (including a token rotation) must not
                // leave the account spinner on. Logout or a newer job owns its
                // own state and must not be overwritten by this completion.
                if (accountRefreshJob === thisJob) {
                    _state.update { it.copy(account = it.account.copy(loading = false)) }
                }
            }
        }
    }

    private fun refreshPaymentVisibility() {
        if (!_state.value.account.loggedIn || paymentVisibilityJob?.isActive == true ||
            !paymentVisibilityRefresh.shouldRefresh(SystemClock.elapsedRealtime())) return
        val session = accountRepository.session() ?: return
        paymentVisibilityJob = viewModelScope.launch {
            val result = runCatchingPreservingCancellation { accountRepository.paymentVisible() }
                .getOrDefault(pw.idrug.connections.play.PaymentVisibility.UNAVAILABLE)
            if (!accountRepository.isCurrentSession(session)) return@launch
            paymentVisibilityRefresh.completed(result, SystemClock.elapsedRealtime())
            _state.update { current ->
                val visible = when (result) {
                    pw.idrug.connections.play.PaymentVisibility.VISIBLE -> true
                    pw.idrug.connections.play.PaymentVisibility.DENIED -> false
                    pw.idrug.connections.play.PaymentVisibility.UNAVAILABLE -> false
                }
                current.copy(account = current.account.copy(paymentVisible = visible,
                    paymentVisibilityResolved = current.account.paymentVisibilityResolved ||
                        result != pw.idrug.connections.play.PaymentVisibility.UNAVAILABLE))
            }
        }
    }

    fun refreshAccountDevices(
        silent: Boolean = false
    ) {
        if (!accountRepository.isLoggedIn || !_state.value.account.loggedIn) return
        if (accountDevicesRefreshJob?.isActive == true) return
        _state.update { current ->
            current.copy(
                account = current.account.copy(
                    devices = current.account.devices.copy(loading = true)
                )
            )
        }
        accountDevicesRefreshJob = viewModelScope.launch {
            val thisJob = coroutineContext[Job]
            try {
                runCatchingPreservingCancellation {
                    accountRepository.loadDevices()
                }
                    .onSuccess { devices ->
                        _state.update { current ->
                            current.copy(
                                account = current.account.copy(
                                    devices = current.account.devices.copy(
                                        snapshot = devices,
                                        loading = false
                                    )
                                )
                            )
                        }
                    }
                    .onFailure { failure ->
                        if (failure is AccountAuthRequiredException) {
                            expireAccountSession()
                        } else {
                            _state.update { current ->
                                current.copy(
                                    account = current.account.copy(
                                        devices = current.account.devices.copy(loading = false)
                                    )
                                )
                            }
                            if (!silent || _state.value.account.devices.snapshot == null) {
                                _events.tryEmit(
                                    HomeEvent.Message(
                                        text = failure.accountDevicesMessage(
                                            fallback = R.string.account_devices_load_failed
                                        ),
                                        tone = AppMessageTone.ERROR
                                    )
                                )
                            }
                        }
                    }
            } finally {
                if (accountDevicesRefreshJob === thisJob) {
                    _state.update { current -> current.copy(account = current.account.copy(
                        devices = current.account.devices.copy(loading = false))) }
                }
            }
        }
    }

    fun deleteAccountDevice(deviceId: String) {
        val account = _state.value.account
        val device = account.devices.snapshot?.devices
            ?.firstOrNull { it.id == deviceId }
            ?: return
        if (
            !device.state.canUnlink() ||
            !device.canDelete ||
            deviceId in account.devices.deletingDeviceIds ||
            accountDeviceRemovalJobs[deviceId]?.isActive == true
        ) {
            return
        }

        val operationSession = accountRepository.session() ?: return
        _state.update { current ->
            current.copy(
                account = current.account.copy(
                    devices = current.account.devices.copy(
                        deletingDeviceIds = current.account.devices.deletingDeviceIds + deviceId
                    )
                )
            )
        }
        val job = viewModelScope.launch {
            pw.idrug.connections.account.executeDeviceRemoval(
                remove = { accountRepository.deleteDevice(deviceId) },
                onRemoved = onRemoved@{ removal ->
                    if (!accountRepository.isCurrentSession(operationSession)) return@onRemoved
                    applyAccountDeviceRemoval(removal)
                    removedDeviceIdsAwaitingSync.add(deviceId)
                    _events.tryEmit(
                        HomeEvent.Message(
                            text = appString(
                                if (removal.status == AccountDeviceRemovalStatus.REMOVING) {
                                    R.string.account_device_unlink_pending
                                } else {
                                    R.string.account_device_unlink_complete
                                }
                            ),
                            tone = AppMessageTone.SUCCESS
                        )
                    )
                },
                onFailure = onFailure@{ failure ->
                    if (!accountRepository.isCurrentSession(operationSession)) return@onFailure
                    if (failure is AccountAuthRequiredException) {
                        expireAccountSession()
                    } else if (
                        failure is AccountDeviceApiException &&
                        failure.statusCode == 404
                    ) {
                        applyAccountDeviceRemoval(
                            AccountDeviceRemoval(
                                status = AccountDeviceRemovalStatus.COMPLETED,
                                deviceId = deviceId,
                                pendingPanels = emptyList()
                            )
                        )
                        removedDeviceIdsAwaitingSync.add(deviceId)
                        _events.tryEmit(
                            HomeEvent.Message(
                                text = appString(R.string.account_device_already_unlinked),
                                tone = AppMessageTone.INFO
                            )
                        )
                    } else {
                        _events.tryEmit(
                            HomeEvent.Message(
                                text = failure.accountDevicesMessage(
                                    fallback = R.string.account_device_unlink_failed
                                ),
                                tone = AppMessageTone.ERROR
                            )
                        )
                    }
                },
                onFinished = {
                    if (accountDeviceRemovalJobs[deviceId] === coroutineContext[Job]) {
                        _state.update { current -> current.copy(account = current.account.copy(
                            devices = current.account.devices.copy(
                                deletingDeviceIds = current.account.devices.deletingDeviceIds - deviceId))) }
                        accountDeviceRemovalJobs.remove(deviceId)
                    }
                },
            )
            refreshAccountDevices(silent = true)
            recoverSubscriptionAfterDeviceRemoval()
        }
        accountDeviceRemovalJobs[deviceId] = job
    }

    private fun applyAccountDeviceRemoval(removal: AccountDeviceRemoval) {
        _state.update { current ->
            val snapshot = current.account.devices.snapshot ?: return@update current
            current.copy(
                account = current.account.copy(
                    devices = current.account.devices.copy(
                        snapshot = snapshot.afterRemoval(removal)
                    )
                )
            )
        }
    }

    private fun recoverSubscriptionAfterDeviceRemoval() {
        if (removedDeviceIdsAwaitingSync.isEmpty() || accountRecoveryJob?.isActive == true) return
        val session = accountRepository.session() ?: return
        val removedIds = removedDeviceIdsAwaitingSync.toSet()
        accountRecoveryJob = viewModelScope.launch {
            val thisJob = coroutineContext[Job]
            try {
                accountRefreshJob?.cancelAndJoin()
                accountAutoSyncJob?.cancelAndJoin()
                accountDevicesRefreshJob?.cancelAndJoin()
                pw.idrug.connections.account.recoverSubscriptionAfterRemoval(
                    stillActive = { playForeground && accountRepository.isCurrentSession(session) },
                    slotReleased = {
                        val devices = accountRepository.loadDevices()
                        if (!accountRepository.isCurrentSession(session)) throw CancellationException()
                        _state.update { it.copy(account = it.account.copy(
                            devices = it.account.devices.copy(snapshot = devices, loading = false))) }
                        devices.devices.none { it.id in removedIds }
                    },
                    refreshSubscription = {
                        val account = accountRepository.loadAccount()
                        if (!accountRepository.isCurrentSession(session)) throw CancellationException()
                        lastAccountRefreshAtMs = SystemClock.elapsedRealtime()
                        _state.update { it.copy(account = it.account.copy(
                            snapshot = account, loading = false, error = null)) }
                        val url = account.subscriptionUrl?.takeIf { account.subscriptionActive }
                        if (url != null) {
                            _state.update { it.copy(locationsWorking = true) }
                            accountSyncCheckpoint.reset()
                            connectionRepository.syncAccountSubscription(url)
                            accountSyncCheckpoint.succeeded(url)
                            clearAccountSubscriptionAction()
                            refresh()
                        }
                        removedDeviceIdsAwaitingSync.removeAll(removedIds)
                    },
                    retryRefreshOn = { failure ->
                        failure is SubscriptionFailure &&
                            failure.reason == SubscriptionFailureReason.DEVICE_REVOKED
                    }
                )
            } catch (failure: CancellationException) {
                throw failure
            } catch (failure: Exception) {
                if (failure is AccountAuthRequiredException) expireAccountSession()
                else if (!recordAccountSubscriptionAction(failure)) {
                    _state.update { it.copy(account = it.account.copy(error = failure.userMessage())) }
                }
            } finally {
                if (accountRecoveryJob === thisJob) {
                    _state.update { it.copy(locationsWorking = false,
                        account = it.account.copy(loading = false,
                            devices = it.account.devices.copy(loading = false))) }
                    accountRecoveryJob = null
                }
            }
        }
    }

    fun createPayment(days: Int, promoCode: String = "") {
        if (_state.value.account.working) return
        _state.update { it.copy(account = it.account.copy(working = true, error = null)) }
        paymentJob = viewModelScope.launch {
            runCatchingPreservingCancellation { accountRepository.createPayment(days, promoCode) }
                .onSuccess { payment ->
                    awaitingAccountReturn = true
                    _events.emit(HomeEvent.OpenExternalUrl(payment.url))
                }
                .onFailure { failure ->
                    _state.update {
                        it.copy(account = it.account.copy(error = failure.userMessage()))
                    }
                }
            _state.update { it.copy(account = it.account.copy(working = false)) }
        }
    }

    fun claimFreeTrial() {
        if (_state.value.account.working || _state.value.account.snapshot?.freeTrialAvailable != true) return
        _state.update { it.copy(account = it.account.copy(working = true, error = null)) }
        viewModelScope.launch {
            try {
                runCatchingPreservingCancellation { accountRepository.claimFreeTrial() }
                    .onSuccess {
                        _events.emit(HomeEvent.Message(appString(R.string.account_free_trial_granted), AppMessageTone.SUCCESS))
                        refreshAccount()
                    }
                    .onFailure { failure ->
                        if (failure is AccountAuthRequiredException) expireAccountSession()
                        else _state.update { it.copy(account = it.account.copy(error = failure.userMessage())) }
                    }
            } finally {
                _state.update { it.copy(account = it.account.copy(working = false)) }
            }
        }
    }

    suspend fun validatePromo(days: Int, promoCode: String): pw.idrug.connections.account.PromoQuote =
        accountRepository.validatePromo(days, promoCode)

    fun openTrustedAccountDevices() {
        refreshAccountDevices()
    }

    fun openTelegramBinding() {
        if (_state.value.account.working) return
        _state.update { it.copy(account = it.account.copy(working = true, error = null)) }
        paymentJob = viewModelScope.launch {
            try {
                runCatchingPreservingCancellation { accountRepository.telegramBindingUrl() }
                    .onSuccess { url ->
                        awaitingAccountReturn = true
                        _events.emit(HomeEvent.OpenExternalUrl(url))
                    }
                    .onFailure { failure ->
                        _state.update { it.copy(account = it.account.copy(error = failure.userMessage())) }
                    }
            } finally {
                _state.update { it.copy(account = it.account.copy(working = false)) }
            }
        }
    }

    fun onPlayForegroundChanged(foreground: Boolean) {
        playForeground = foreground
        _state.update { it.copy(account = it.account.copy(playPaymentAvailable = true)) }
        if (foreground) {
            refreshPaymentVisibility()
            recoverSubscriptionAfterDeviceRemoval()
            _state.value.account.snapshot?.let(::maybeAutoSyncAccount)
            if (awaitingAccountReturn) {
                awaitingAccountReturn = false
                accountSyncCheckpoint.reset()
                refreshAccount()
            }
        }
    }

    fun syncAccountLocations() {
        if (_state.value.locationsWorking) return
        val subscriptionUrl = _state.value.account.snapshot?.subscriptionUrl
        if (subscriptionUrl.isNullOrBlank()) {
            _state.update { it.copy(error = appString(R.string.error_account_subscription_missing)) }
            return
        }
        val session = accountRepository.session() ?: return
        accountAutoSyncJob = viewModelScope.launch {
            val thisJob = coroutineContext[Job]
            _state.update { it.copy(locationsWorking = true, error = null) }
            try {
                runCatchingPreservingCancellation {
                    connectionRepository.syncAccountSubscription(subscriptionUrl)
                }
                    .onSuccess { result ->
                        if (!accountRepository.isCurrentSession(session)) return@onSuccess
                        accountSyncCheckpoint.succeeded(subscriptionUrl)
                        clearAccountSubscriptionAction()
                        _events.emit(HomeEvent.Message(appString(R.string.subscription_updated_count, result.profileCount), AppMessageTone.SUCCESS))
                    }
                    .onFailure { failure ->
                        if (!recordAccountSubscriptionAction(failure)) {
                            _state.update { it.copy(error = failure.userMessage()) }
                        }
                    }
            } finally {
                if (accountAutoSyncJob === thisJob) _state.update { it.copy(locationsWorking = false) }
            }
            refresh()
        }
    }

    private val settingsWriteMutex = kotlinx.coroutines.sync.Mutex()

    fun updateBooleanSetting(key: String, enabled: Boolean) {
        viewModelScope.launch {
            settingsWriteMutex.withLock { updateBooleanSettingPersisted(key, enabled) }
        }
    }

    private suspend fun updateBooleanSettingPersisted(key: String, enabled: Boolean) {
        if (key == "pushNotifications") {
            pw.idrug.connections.play.PlayPushNotifications.setEnabled(getApplication(), enabled)
            if (enabled) viewModelScope.launch {
                runCatchingPreservingCancellation {
                    val token = pw.idrug.connections.play.PlayPushNotifications.currentToken(getApplication())
                    if (token != null) pw.idrug.connections.auth.NativeGoogleAuth(getApplication())
                        .refreshBackendDeviceToken(token)
                }
            }
        }
        if (key == IDrugDiagnostics.PREFERENCE_KEY) {
            if (!withContext(Dispatchers.IO) { enginePrefs.edit().putBoolean(key, enabled).commit() }) {
                _state.update { it.copy(error = appString(R.string.error_action_failed)) }
                return
            }
        } else {
            enginePrefs.edit().putBoolean(key, enabled).apply()
        }
        if (key == IDrugDiagnostics.PREFERENCE_KEY) {
            IDrugDiagnostics.setEnabled(enabled)
        }
        _state.update { it.copy(settings = readSettings()) }
        if (key == SubscriptionAutoUpdateScheduler.PREFERENCE_KEY) {
            SubscriptionAutoUpdateScheduler.configure(getApplication(), enabled)
            if (enabled) {
                refreshExternalSubscriptionsOnEntry(force = true)
            } else {
                subscriptionAutoRefreshJob?.cancel()
            }
        }
        if (key == "detailedNotification" || key == "liveUsageChip") {
            connectionRepository.controller.refreshNotificationSettings()
        }
        if (key == pw.idrug.connections.connection.SubscriptionRefreshPolicy.LOW_BATTERY_KEY) {
            configureSubscriptionUpdates()
        }
    }

    fun updateSubscriptionRefreshHours(hours: Int) {
        val policy = pw.idrug.connections.connection.SubscriptionRefreshPolicy
        enginePrefs.edit().putInt(policy.INTERVAL_KEY, policy.interval(hours)).apply()
        configureSubscriptionUpdates()
        _state.update { it.copy(settings = readSettings()) }
    }

    private fun configureSubscriptionUpdates() {
        SubscriptionAutoUpdateScheduler.configure(getApplication(),
            enginePrefs.getBoolean(SubscriptionAutoUpdateScheduler.PREFERENCE_KEY, true))
    }

    private fun shouldDeferAutomaticSubscriptionRefresh(): Boolean {
        if (!enginePrefs.getBoolean(pw.idrug.connections.connection.SubscriptionRefreshPolicy.LOW_BATTERY_KEY, true)) return false
        val battery = getApplication<Application>().getSystemService(android.os.BatteryManager::class.java)
            ?: return false
        return !battery.isCharging && battery.getIntProperty(android.os.BatteryManager.BATTERY_PROPERTY_CAPACITY) in 0..15
    }

    fun updateSubscriptionHwidMode(mode: SubscriptionHwidMode) {
        connectionRepository.changeSubscriptionHwidMode(mode)
        _state.update { it.copy(settings = readSettings()) }
    }

    fun updateWebsiteRoutingMode(mode: WebsiteRoutingMode) {
        viewModelScope.launch { settingsWriteMutex.withLock { updateWebsiteRoutingModePersisted(mode) } }
    }

    private suspend fun updateWebsiteRoutingModePersisted(mode: WebsiteRoutingMode) {
        val configuration = _state.value.selectedLocation?.selectedVariant?.configuration
        if (configuration?.fullProfile?.hasRoutingRules == true || mode == readUserWebsiteRoutingMode()) return
        if (mode == WebsiteRoutingMode.SMART) connectionRepository.prepareSmartRouting()
        beginRuntimeApply(R.string.settings_proxy_mode, "WEBSITE")
        if (!withContext(Dispatchers.IO) {
            enginePrefs.edit().putString(WebsiteRoutingPreferenceKeys.USER_MODE, mode.preferenceValue).commit()
        }
        ) {
            failRuntimeApply(appString(R.string.error_action_failed))
            return
        }
        applyEffectiveProxyMode(
            _state.value.selectedLocation?.selectedVariant?.configuration
        )
        _state.update { it.copy(settings = readSettings()) }
        completeRuntimePersistence()
    }

    /** Server-managed Smart overrides website rules, while the saved user choice stays intact. */
    private fun applyEffectiveProxyMode(configuration: ProxyConfiguration?): WebsiteRoutingMode {
        val userMode = readUserWebsiteRoutingMode()
        val effectiveMode = effectiveWebsiteRoutingMode(
            userMode = userMode,
            serverManaged = configuration?.usesServerManagedRouting() == true
        )
        if (enginePrefs.getString(WebsiteRoutingPreferenceKeys.EFFECTIVE_MODE, null) !=
            effectiveMode.preferenceValue
        ) {
            enginePrefs.edit()
                .putString(
                    WebsiteRoutingPreferenceKeys.EFFECTIVE_MODE,
                    effectiveMode.preferenceValue
                )
                .apply()
        }
        return effectiveMode
    }

    private fun readUserWebsiteRoutingMode(): WebsiteRoutingMode {
        val storedMode = enginePrefs.getString(WebsiteRoutingPreferenceKeys.USER_MODE, null)
        val mode = resolveUserWebsiteRoutingMode(
            storedUserMode = storedMode,
            legacyEffectiveMode = enginePrefs.getString(
                WebsiteRoutingPreferenceKeys.EFFECTIVE_MODE,
                null
            )
        )
        if (storedMode != mode.preferenceValue) {
            enginePrefs.edit()
                .putString(WebsiteRoutingPreferenceKeys.USER_MODE, mode.preferenceValue)
                .apply()
        }
        return mode
    }

    fun updateDnsProvider(provider: DnsProvider) {
        viewModelScope.launch { settingsWriteMutex.withLock { updateDnsProviderPersisted(provider) } }
    }

    private suspend fun updateDnsProviderPersisted(provider: DnsProvider) {
        if (_state.value.trafficRulesWorking) return
        beginRuntimeApply(R.string.settings_dns_provider, RUNTIME_SCOPE_SETTINGS)
        if (!withContext(Dispatchers.IO) { enginePrefs.edit().putString("dnsProvider", provider.preferenceValue).commit() }) {
            failRuntimeApply(appString(R.string.error_action_failed))
            return
        }
        _state.update { it.copy(settings = readSettings()) }
        completeRuntimePersistence()
    }

    fun onLoggedIn() {
        accountVisibilityGeneration++
        accountRecoveryJob?.cancel()
        accountRecoveryJob = null
        accountAutoSyncJob?.cancel()
        accountAutoSyncJob = null
        accountDevicesRefreshJob?.cancel()
        accountDevicesRefreshJob = null
        accountDeviceRemovalJobs.values.toList().forEach { it.cancel() }
        accountDeviceRemovalJobs.clear()
        removedDeviceIdsAwaitingSync.clear()
        accountSyncCheckpoint.reset()
        accountRetirementJob?.cancel()
        accountRetirementJob = null
        paymentJob?.cancel()
        accountRefreshJob?.cancel()
        accountRefreshJob = null
        accountReferralClaimJob?.cancel()
        accountReferralClaimJob = null
        paymentVisibilityJob?.cancel()
        paymentVisibilityJob = null
        paymentVisibilityRefresh.reset()
        lastAccountRefreshAtMs = 0L
        _state.update { it.copy(
            account = AccountUiState(loggedIn = true),
            locationsWorking = false,
            idrugProtocolSections = emptyList(),
            idrugSubscription = null
        ) }
        refresh()
    }

    fun onLoggedOut() {
        accountVisibilityGeneration++
        paymentJob?.cancel()
        paymentJob = null
        awaitingAccountReturn = false
        accountRecoveryJob?.cancel()
        accountRecoveryJob = null
        accountAutoSyncJob?.cancel()
        accountAutoSyncJob = null
        removedDeviceIdsAwaitingSync.clear()
        accountSyncCheckpoint.reset()
        lastAccountRefreshAtMs = 0L
        accountRefreshJob?.cancel()
        accountRefreshJob = null
        accountReferralClaimJob?.cancel()
        accountReferralClaimJob = null
        paymentVisibilityJob?.cancel()
        paymentVisibilityJob = null
        paymentVisibilityRefresh.reset()
        accountDevicesRefreshJob?.cancel()
        accountDevicesRefreshJob = null
        accountDeviceRemovalJobs.values.toList().forEach { it.cancel() }
        accountDeviceRemovalJobs.clear()
        _state.update { it.copy(account = AccountUiState(loggedIn = false), locationsWorking = false) }
        retireLoggedOutAccountSubscriptions()
        refresh()
    }

    private fun retireLoggedOutAccountSubscriptions() {
        if (accountRetirementJob?.isActive == true ||
            connectionRepository.profileStore.accountSubscriptionNames().isEmpty()) return
        accountRetirementJob = viewModelScope.launch {
            runCatchingPreservingCancellation {
                connectionRepository.reconcileAccountSubscriptionAccess(
                    currentAccountId = null,
                    currentUrl = null,
                    signedIn = false,
                    active = false
                )
            }.onSuccess { changed ->
                if (changed) refresh()
            }.onFailure { failure ->
                _state.update { it.copy(error = failure.userMessage()) }
            }
        }
    }

    private fun expireAccountSession() {
        accountRepository.logoutLocal()
        onLoggedOut()
        _events.tryEmit(
            HomeEvent.Message(
                text = appString(R.string.account_sign_in_required),
                tone = AppMessageTone.ERROR
            )
        )
    }

    private fun maybeAutoSyncAccount(account: AccountSnapshot) {
        if (accountRecoveryJob?.isActive == true || accountAutoSyncJob?.isActive == true) return
        val url = account.subscriptionUrl?.takeIf { account.subscriptionActive } ?: return
        if (!accountSyncCheckpoint.shouldSync(url, SystemClock.elapsedRealtime())) return
        val session = accountRepository.session() ?: return
        accountAutoSyncJob = viewModelScope.launch {
            val thisJob = coroutineContext[Job]
            _state.update { it.copy(locationsWorking = true) }
            try {
                runCatchingPreservingCancellation {
                    connectionRepository.syncAccountSubscription(url, automatic = true)
                }.onSuccess {
                    if (!accountRepository.isCurrentSession(session)) return@onSuccess
                    accountSyncCheckpoint.succeeded(url)
                    clearAccountSubscriptionAction()
                    refresh()
                }.onFailure { failure ->
                    if (!accountRepository.isCurrentSession(session)) return@onFailure
                    accountSyncCheckpoint.failed(url, SystemClock.elapsedRealtime(),
                        failure.subscriptionFailureRetryability() ==
                            pw.idrug.connections.engine.data.network.SubscriptionFailureRetryability.RETRYABLE)
                    if (!recordAccountSubscriptionAction(failure)) {
                        _state.update { current -> current.copy(error = failure.userMessage()) }
                    }
                }
            } finally {
                if (accountAutoSyncJob === thisJob) _state.update { it.copy(locationsWorking = false) }
            }
        }
    }

    private fun recordAccountSubscriptionAction(failure: Throwable): Boolean {
        val subscriptionFailure = failure.findSubscriptionFailure() ?: return false
        val reason = when (subscriptionFailure.reason) {
            SubscriptionFailureReason.DEVICE_LIMIT_EXCEEDED ->
                AccountSubscriptionActionReason.DEVICE_LIMIT
            SubscriptionFailureReason.DEVICE_ID_REQUIRED ->
                AccountSubscriptionActionReason.DEVICE_ID_REQUIRED
            SubscriptionFailureReason.DEVICE_REVOKED ->
                AccountSubscriptionActionReason.DEVICE_UNLINKED
            else -> return false
        }
        val action = AccountSubscriptionActionUi(
            reason = reason,
            limit = subscriptionFailure.problem?.limit
                ?.takeIf { it in 0..MAX_ACCOUNT_DEVICE_LIMIT },
            used = subscriptionFailure.problem?.used
                ?.takeIf { it >= 0 },
            retainedConfigurationCount =
                subscriptionFailure.retainedConfigurationCount.coerceAtLeast(0)
        )
        _state.update { current ->
            current.copy(
                account = current.account.copy(subscriptionAction = action),
                error = null
            )
        }
        _events.tryEmit(
            HomeEvent.Message(
                text = appString(reason.messageResource()),
                tone = AppMessageTone.WARNING
            )
        )
        return true
    }

    private fun clearAccountSubscriptionAction() {
        _state.update { current ->
            if (current.account.subscriptionAction == null) {
                current
            } else {
                current.copy(
                    account = current.account.copy(subscriptionAction = null)
                )
            }
        }
    }

    private fun Throwable.findSubscriptionFailure(): SubscriptionFailure? {
        var current: Throwable? = this
        val visited = mutableSetOf<Throwable>()
        while (current != null && visited.add(current)) {
            if (current is SubscriptionFailure) return current
            current = current.cause
        }
        return null
    }

    private fun readSettings(): ConnectionSettingsUi = ConnectionSettingsUi(
        blockQuicEnabled = enginePrefs.getBoolean("blockQuicEnabled", false),
        websiteRoutingMode = readUserWebsiteRoutingMode(),
        dnsProvider = DnsProvider.fromPreference(enginePrefs.getString("dnsProvider", "cloudflare")),
        detailedNotification = enginePrefs.getBoolean("detailedNotification", true),
        liveUsageChip = enginePrefs.getBoolean("liveUsageChip", false),
        autoUpdateSubscriptions = enginePrefs.getBoolean(
            SubscriptionAutoUpdateScheduler.PREFERENCE_KEY,
            true
        ),
        subscriptionHwidMode = connectionRepository.profileStore.subscriptionHwidMode,
        pushNotifications = pw.idrug.connections.play.PlayPushNotifications.enabled(getApplication()),
        diagnosticLoggingEnabled = enginePrefs.getBoolean(IDrugDiagnostics.PREFERENCE_KEY, false),
        subscriptionRefreshHours = pw.idrug.connections.connection.SubscriptionRefreshPolicy.interval(
            enginePrefs.getInt(pw.idrug.connections.connection.SubscriptionRefreshPolicy.INTERVAL_KEY,
                pw.idrug.connections.connection.SubscriptionRefreshPolicy.DEFAULT_INTERVAL_HOURS)),
        deferSubscriptionsOnLowBattery = enginePrefs.getBoolean(
            pw.idrug.connections.connection.SubscriptionRefreshPolicy.LOW_BATTERY_KEY, true),
    )

    private fun readLocationLayoutMode(): LocationLayoutMode = runCatching {
        LocationLayoutMode.valueOf(
            uiPrefs.getString(KEY_LOCATION_LAYOUT, LocationLayoutMode.GRID.name).orEmpty()
        )
    }.getOrDefault(LocationLayoutMode.GRID)

    private fun readSubscriptionDetailsExpansion(): Map<String, Boolean> =
        decodeSubscriptionDetailsExpansionPreferences(uiPrefs.all)

    private fun loadInstalledUserApps(): List<InstalledAppModel> {
        val context = getApplication<Application>()
        val packageManager = context.packageManager
        val launcherIntent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_LAUNCHER)
        val resolved = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.queryIntentActivities(
                launcherIntent,
                PackageManager.ResolveInfoFlags.of(0)
            )
        } else {
            @Suppress("DEPRECATION")
            packageManager.queryIntentActivities(launcherIntent, 0)
        }
        return resolved.asSequence()
            .filter { it.activityInfo.packageName != context.packageName }
            .filter { it.activityInfo.applicationInfo.enabled }
            .distinctBy { it.activityInfo.packageName }
            .map { item ->
                InstalledAppModel(
                    packageName = item.activityInfo.packageName,
                    systemApp = item.activityInfo.applicationInfo.flags and (ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) != 0,
                    label = item.loadLabel(packageManager).toString()
                        .ifBlank { item.activityInfo.packageName },
                    icon = runCatching {
                        item.loadIcon(packageManager).toBitmap(
                            width = APP_ICON_SIZE,
                            height = APP_ICON_SIZE,
                            config = Bitmap.Config.ARGB_8888
                        )
                    }.getOrNull()
                )
            }
            .sortedBy { it.label.lowercase(currentLocale()) }
            .toList()
    }

    private fun persistSelectedLocation(locationId: String) {
        uiPrefs.edit().putString(KEY_SELECTED_LOCATION, locationId).apply()
    }

    private fun currentLocale(): Locale =
        getApplication<Application>().resources.configuration.locales[0] ?: Locale.getDefault()

    private fun appString(id: Int, vararg args: Any): String =
        getApplication<Application>().getString(id, *args)

    private fun Throwable.userMessage(): String {
        val physicalNetworkAvailable = runCatching {
            val manager = getApplication<Application>()
                .getSystemService(android.net.ConnectivityManager::class.java)
                ?: return@runCatching null
            @Suppress("DEPRECATION")
            manager.allNetworks.any { network ->
                val caps = manager.getNetworkCapabilities(network)
                caps?.hasCapability(android.net.NetworkCapabilities.NET_CAPABILITY_INTERNET) == true &&
                    !caps.hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN)
            }
        }.getOrNull()
        networkErrorMessage(this, physicalNetworkAvailable)?.let { return appString(it) }
        val raw = message?.takeIf(String::isNotBlank) ?: return appString(R.string.error_action_failed)
        return when (raw.trim().trimEnd('.')) {
            "Вставьте ссылку подписки или подключения" -> appString(R.string.error_import_link_required)
            "Импортируемые данные слишком большие" -> appString(R.string.error_import_too_large)
            "Подписка должна использовать защищённую HTTPS-ссылку",
            "Подписка должна использовать защищенную HTTPS-ссылку" -> appString(R.string.error_import_https_required)
            "Не удалось распознать поддерживаемое подключение" -> appString(R.string.error_import_unsupported)
            "Подписка не найдена" -> appString(R.string.error_subscription_not_found)
            "Можно обновить только стороннюю подписку" -> appString(R.string.error_subscription_external_only)
            "Введите название подписки" -> appString(R.string.error_subscription_title_required)
            "Введите корректную HTTPS-ссылку" -> appString(R.string.error_subscription_url_invalid)
            "Такая подписка уже добавлена" -> appString(R.string.error_subscription_duplicate)
            "Удаление доступно только для ручного подключения" -> appString(R.string.error_manual_delete_only)
            "Подписка не содержит совместимых подключений" -> appString(R.string.error_subscription_empty)
            "Операция уже выполняется" -> appString(R.string.error_operation_in_progress)
            else -> raw
        }
    }

    private fun Throwable.accountDevicesMessage(fallback: Int): String = when (this) {
        is AccountAuthRequiredException -> appString(R.string.account_sign_in_required)
        is AccountDeviceApiException -> when {
            statusCode == 409 -> appString(R.string.account_device_busy)
            statusCode == 429 -> appString(R.string.account_devices_rate_limited)
            statusCode >= 500 -> appString(R.string.account_devices_service_unavailable)
            else -> appString(fallback)
        }
        else -> appString(fallback)
    }

    private companion object {
        const val UI_PREFS = "idrug_ui"
        const val ENGINE_PREFS = IDrugPreferences.ENGINE
        const val KEY_SELECTED_LOCATION = "selected_location"
        const val KEY_LAST_ACCOUNT_ID = "last_account_id"
        const val KEY_LAST_ACCOUNT_SUBSCRIPTION_URL = "last_account_subscription_url"
        const val KEY_LAST_ACCOUNT_DISPLAY_NAME = "last_account_display_name"
        const val KEY_LAST_ACCOUNT_SESSION_FINGERPRINT = "last_account_session_fingerprint"
        const val KEY_LOCATION_LAYOUT = "location_layout"
        const val APP_ICON_SIZE = 96
        const val MAX_ACCOUNT_DEVICE_LIMIT = 5
        const val TRUSTED_ACCOUNT_DEVICES_URL = "https://idrug.pw/account/devices"
        const val ACCOUNT_REFRESH_TTL_MS = 5 * 60 * 1_000L
        const val ENTRY_REFRESH_GUARD_MS = 5 * 60 * 1_000L
        const val RUNTIME_SCOPE_SETTINGS = "SETTINGS"
        const val RUNTIME_SCOPE_ROUTING = "ROUTING"
        const val RUNTIME_APPLIED_VISIBLE_MILLIS = 2_500L
        const val RUNTIME_NEXT_CONNECTION_VISIBLE_MILLIS = 4_000L
    }
}

private const val SUBSCRIPTION_DETAILS_EXPANSION_PREFIX = "subscription_details_expanded."

private fun AccountSubscriptionActionReason.messageResource(): Int = when (this) {
    AccountSubscriptionActionReason.DEVICE_LIMIT ->
        R.string.account_subscription_device_limit_message
    AccountSubscriptionActionReason.DEVICE_ID_REQUIRED ->
        R.string.account_subscription_hwid_required_message
    AccountSubscriptionActionReason.DEVICE_UNLINKED ->
        R.string.account_subscription_device_unlinked_message
}

private fun SystemTrafficRule.operationLabelResource(): Int = when (this) {
    SystemTrafficRule.TRAFFIC_SNIFFING -> R.string.routing_system_sniff
    SystemTrafficRule.DNS_HIJACK -> R.string.routing_system_dns
    SystemTrafficRule.ICMP_BYPASS -> R.string.routing_system_icmp
    SystemTrafficRule.BLOCK_QUIC -> R.string.routing_system_quic
    SystemTrafficRule.BLOCK_ADS -> R.string.routing_system_ads
    SystemTrafficRule.MUX -> R.string.routing_transport_mux
    SystemTrafficRule.XUDP -> R.string.routing_transport_xudp
}

private val ConnectionState.isTransitioning: Boolean
    get() = this == ConnectionState.CONNECTING || this == ConnectionState.DISCONNECTING

private fun HomeUiState.mapLocations(
    transform: (ConnectionLocationUi) -> ConnectionLocationUi
): HomeUiState = copy(
    idrugProtocolSections = idrugProtocolSections.map { section ->
        section.copy(locations = section.locations.map(transform))
    },
    externalSubscriptions = externalSubscriptions.map { subscription ->
        subscription.copy(
            protocolSections = subscription.protocolSections.map { section ->
                section.copy(locations = section.locations.map(transform))
            }
        )
    },
    manualProtocolSections = manualProtocolSections.map { section ->
        section.copy(locations = section.locations.map(transform))
    }
)
