package pw.idrug.connections.home

import android.Manifest
import android.content.ActivityNotFoundException
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import android.net.VpnService
import android.os.Build
import android.os.Bundle
import android.view.HapticFeedbackConstants
import androidx.activity.ComponentActivity
import androidx.activity.compose.PredictiveBackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedContentTransitionScope
import androidx.compose.animation.core.FastOutLinearInEasing
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.Rule
import androidx.compose.material.icons.rounded.Apps
import androidx.compose.material.icons.rounded.Person
import androidx.compose.material.icons.rounded.Settings
import androidx.compose.material.icons.rounded.Shield
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MediumFlexibleTopAppBar
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.TopAppBarScrollBehavior
import androidx.compose.material3.TwoRowsTopAppBar
import androidx.compose.material3.adaptive.navigationsuite.NavigationSuiteScaffold
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.lerp
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.IntOffset
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import java.io.File
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.launch
import pw.idrug.connections.Application
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.R
import pw.idrug.connections.auth.NativeGoogleAuth
import pw.idrug.connections.connection.WebsiteRoutingMode
import pw.idrug.connections.connection.GLOBAL_APP_ROUTING_KEY
import pw.idrug.connections.connection.SystemTrafficRule
import pw.idrug.connections.connection.SubscriptionAutoUpdateScheduler
import pw.idrug.connections.diagnostics.DiagnosticExporter
import pw.idrug.connections.ui.theme.IDrugExpressiveTheme
import pw.idrug.connections.util.runCatchingPreservingCancellation
import pw.idrug.connections.vpn.IDrugVpnService

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
class HomeActivity : ComponentActivity() {
    private val viewModel: HomeViewModel by viewModels()
    private val appMessages = MutableSharedFlow<AppMessage>(
        extraBufferCapacity = 8,
        onBufferOverflow = BufferOverflow.DROP_OLDEST
    )
    private var requestedDestination by mutableStateOf(HomeDestination.CONNECTION)
    private var familyInviteNonce by mutableIntStateOf(0)
    private var tunnelReceiverRegistered = false
    private val appStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                ACTION_TUNNEL_STATE_CHANGED -> viewModel.refreshTunnelState()
                IDrugVpnService.ACTION_RUNTIME_SETTINGS_APPLIED ->
                    viewModel.onRuntimeSettingsApplied(
                        scope = intent.getStringExtra(
                            IDrugVpnService.EXTRA_RUNTIME_APPLY_SCOPE
                        ),
                        success = intent.getBooleanExtra(
                            IDrugVpnService.EXTRA_RUNTIME_APPLY_SUCCESS,
                            false
                        )
                    )
                SubscriptionAutoUpdateScheduler.ACTION_SUBSCRIPTIONS_UPDATED -> viewModel.refresh()
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        pw.idrug.connections.referral.ReferralStore(applicationContext).capture(intent?.dataString)
        if (pw.idrug.connections.family.FamilyInviteStore(applicationContext).capture(intent?.dataString)) {
            familyInviteNonce++
        }
        requestedDestination = destinationFromIntent(intent)
        enableEdgeToEdge()
        setContent {
            IDrugExpressiveTheme {
                val state by viewModel.state.collectAsStateWithLifecycle()
                val scope = rememberCoroutineScope()
                val appView = LocalView.current
                val tapHaptic: () -> Unit = remember(appView) {
                    {
                        appView.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY)
                        Unit
                    }
                }
                val snackbarHostState = remember { SnackbarHostState() }
                val auth = remember { NativeGoogleAuth(applicationContext) }
                var authWorking by remember { mutableStateOf(false) }
                var pendingConnect by remember { mutableStateOf(false) }
                var showVpnDisclosure by remember { mutableStateOf(false) }
                var pendingLatencyTest by remember { mutableStateOf(false) }
                var pendingNotificationSetting by remember { mutableStateOf<String?>(null) }
                var connectionNotificationPrompt by remember { mutableStateOf(false) }
                var maintenanceOperation by remember { mutableStateOf<MaintenanceOperation?>(null) }
                var notificationsGranted by remember {
                    mutableStateOf(hasNotificationPermission())
                }
                LifecycleEventEffect(Lifecycle.Event.ON_RESUME) {
                    val granted = hasNotificationPermission()
                    if (granted != notificationsGranted) {
                        notificationsGranted = granted
                        if (granted &&
                            pw.idrug.connections.play.PlayPushNotifications.enabled(this@HomeActivity)
                        ) viewModel.updateBooleanSetting("pushNotifications", true)
                    }
                }
                val launchGoogleAuth: () -> Unit = {
                    if (!authWorking) scope.launch {
                        authWorking = true
                        runCatchingPreservingCancellation {
                            auth.signIn(this@HomeActivity)
                        }
                            .onSuccess {
                                viewModel.onLoggedIn()
                                viewModel.refreshAccount()
                                viewModel.refresh()
                            }
                            .onFailure {
                                postAppMessage(
                                    it.message ?: getString(R.string.google_sign_in_failed),
                                    AppMessageTone.ERROR
                                )
                            }
                        authWorking = false
                    }
                }

                val notificationPermissionLauncher = rememberLauncherForActivityResult(
                    ActivityResultContracts.RequestPermission()
                ) { granted ->
                    val latencyRequest = pendingLatencyTest
                    val connectionRequest = connectionNotificationPrompt
                    connectionNotificationPrompt = false
                    notificationsGranted = granted
                    if (!latencyRequest && pendingNotificationSetting == "pushNotifications" && !granted) {
                        viewModel.updateBooleanSetting("pushNotifications", false)
                    }
                    if (granted && !latencyRequest) {
                        pendingNotificationSetting?.let { key ->
                            viewModel.updateBooleanSetting(key, true)
                        }
                        if (pendingNotificationSetting == null &&
                            pw.idrug.connections.play.PlayPushNotifications.enabled(this@HomeActivity)
                        ) viewModel.updateBooleanSetting("pushNotifications", true)
                    }
                    pendingNotificationSetting = null
                    if (pendingLatencyTest) {
                        pendingLatencyTest = false
                        viewModel.testAllConfigurations()
                    }
                    if (!granted && !connectionRequest) {
                        postAppMessage(
                            R.string.notification_permission_denied,
                            AppMessageTone.WARNING
                        )
                    }
                }
                val vpnPermissionLauncher = rememberLauncherForActivityResult(
                    ActivityResultContracts.StartActivityForResult()
                ) { result ->
                    if (pendingConnect && result.resultCode == RESULT_OK) {
                        viewModel.toggleSelected()
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                            !hasNotificationPermission() && markConnectionNotificationPrompted()
                        ) {
                            connectionNotificationPrompt = true
                            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                        }
                    }
                    pendingConnect = false
                }
                val requestVpnConnection: () -> Unit = {
                    val permissionIntent = VpnService.prepare(this@HomeActivity)
                    if (permissionIntent == null) {
                        viewModel.toggleSelected()
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
                            !hasNotificationPermission() && markConnectionNotificationPrompted()
                        ) {
                            connectionNotificationPrompt = true
                            notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                        }
                    } else {
                        pendingConnect = true
                        vpnPermissionLauncher.launch(permissionIntent)
                    }
                }
                if (showVpnDisclosure) {
                    pw.idrug.connections.play.PlayDisclosureDialog(
                        title = R.string.play_vpn_title,
                        body = R.string.play_vpn_body,
                        confirmLabel = R.string.play_vpn_accept,
                        onConfirm = {
                            if (pw.idrug.connections.play.PlayConsentStore.accept(this@HomeActivity)) {
                                showVpnDisclosure = false
                                requestVpnConnection()
                            } else postAppMessage(R.string.error_action_failed, AppMessageTone.ERROR)
                        },
                        onDismiss = { showVpnDisclosure = false }
                    )
                }
                val collectDiagnostics: () -> Unit = diagnostics@{
                    if (maintenanceOperation != null) return@diagnostics
                    scope.launch {
                        maintenanceOperation = MaintenanceOperation.DIAGNOSTICS
                        try {
                            DiagnosticExporter.export(
                                applicationContext,
                                Application.getConnectionController()
                            ).fold(
                                onSuccess = { shareDiagnostics(it) },
                                onFailure = {
                                    postAppMessage(
                                        R.string.diagnostics_failed,
                                        AppMessageTone.ERROR
                                    )
                                }
                            )
                        } finally {
                            maintenanceOperation = null
                        }
                    }
                }

                LaunchedEffect(snackbarHostState) {
                    appMessages.collectLatest(snackbarHostState::showAppMessage)
                }
                LaunchedEffect(Unit) {
                    viewModel.events.collect { event ->
                        when (event) {
                            is HomeEvent.Message -> postAppMessage(event.text, event.tone)
                            is HomeEvent.OpenExternalUrl -> openExternalUrl(event.url)
                        }
                    }
                }
                val editorEffectsSpec = MaterialTheme.motionScheme.fastEffectsSpec<Float>()
                val editorSpatialSpec = MaterialTheme.motionScheme.defaultSpatialSpec<IntOffset>()
                AnimatedContent(
                    targetState = state.configurationEditor,
                    contentKey = { editor -> editor?.locationId ?: "home" },
                    transitionSpec = {
                        if (targetState != null) {
                            (slideIntoContainer(
                                towards = AnimatedContentTransitionScope.SlideDirection.Left,
                                animationSpec = editorSpatialSpec
                            ) + fadeIn(editorEffectsSpec)) togetherWith
                                (slideOutOfContainer(
                                    towards = AnimatedContentTransitionScope.SlideDirection.Left,
                                    animationSpec = editorSpatialSpec
                                ) + fadeOut(editorEffectsSpec))
                        } else {
                            (slideIntoContainer(
                                towards = AnimatedContentTransitionScope.SlideDirection.Right,
                                animationSpec = editorSpatialSpec
                            ) + fadeIn(editorEffectsSpec)) togetherWith
                                (slideOutOfContainer(
                                    towards = AnimatedContentTransitionScope.SlideDirection.Right,
                                    animationSpec = editorSpatialSpec
                                ) + fadeOut(editorEffectsSpec))
                        }
                    },
                    label = "configuration-editor"
                ) { editor ->
                    if (editor == null) {
                        HomeShell(
                                requestedDestination = requestedDestination,
                                familyInviteNonce = familyInviteNonce,
                                state = state,
                                latencyState = viewModel.latencyState,
                                snackbarHostState = snackbarHostState,
                                onNavigationHaptic = tapHaptic,
                                onSelectLocation = { tapHaptic(); viewModel.selectLocation(it) },
                                onSelectVariant = { locationId, variantId ->
                                    tapHaptic()
                                    viewModel.selectVariant(locationId, variantId)
                                },
                                onDeleteLocation = { tapHaptic(); viewModel.deleteLocation(it) },
                                onEditLocation = { tapHaptic(); viewModel.openConfigurationEditor(it) },
                                onRefreshSubscription = {
                                    tapHaptic()
                                    viewModel.refreshExternalSubscription(it)
                                },
                                onRenameSubscription = { id, title ->
                                    tapHaptic()
                                    viewModel.renameExternalSubscription(id, title)
                                },
                                onChangeSubscriptionUrl = { id, url ->
                                    tapHaptic()
                                    viewModel.changeExternalSubscriptionUrl(id, url)
                                },
                                onDeleteSubscription = {
                                    tapHaptic()
                                    viewModel.deleteExternalSubscription(it)
                                },
                                onSubscriptionDetailsExpansionChange =
                                    viewModel::updateSubscriptionDetailsExpansion,
                                onToggle = {
                                    if (state.connected || state.connectionCancellable || state.automaticReconnecting) {
                                        viewModel.toggleSelected()
                                    } else if (!pw.idrug.connections.play.PlayConsentStore.accepted(this@HomeActivity)) {
                                        showVpnDisclosure = true
                                    } else {
                                        requestVpnConnection()
                                    }
                                },
                                onAddLocation = {
                                    tapHaptic()
                                    viewModel.addLocation(it)
                                },
                                onRefreshLocations = {
                                    tapHaptic()
                                    viewModel.syncAccountLocations()
                                },
                                onLocationLayoutMode = {
                                    tapHaptic()
                                    viewModel.updateLocationLayoutMode(it)
                                },
                                onTestConfiguration = {
                                    tapHaptic()
                                    viewModel.testConfiguration(it)
                                },
                                onTestAllConfigurations = {
                                    tapHaptic()
                                    if (hasNotificationPermission()) {
                                        viewModel.testAllConfigurations()
                                    } else {
                                        pendingLatencyTest = true
                                        pendingNotificationSetting = null
                                        notificationPermissionLauncher.launch(
                                            Manifest.permission.POST_NOTIFICATIONS
                                        )
                                    }
                                },
                                onCancelLatencyTests = {
                                    tapHaptic()
                                    viewModel.cancelLatencyTests()
                                },
                                onLoadRouting = viewModel::loadRoutingEditor,
                                onRoutingMode = { tapHaptic(); viewModel.updateRoutingMode(it) },
                                onRoutingSearch = viewModel::updateRoutingSearch,
                                onRoutingSelectedFilter = {
                                    tapHaptic()
                                    viewModel.setRoutingSelectedFilter(it)
                                },
                                onRoutingApp = { tapHaptic(); viewModel.toggleRoutingApp(it) },
                                onRoutingClear = { tapHaptic(); viewModel.clearRoutingSelection() },
                                onRoutingSelectAll = {
                                    tapHaptic()
                                    viewModel.selectAllVisibleRoutingApps()
                                },
                                onRoutingPreset = {
                                    tapHaptic()
                                    viewModel.applyRoutingBypassPreset(it)
                                },
                                onUpsertTrafficRule = {
                                    tapHaptic()
                                    viewModel.upsertTrafficRule(it)
                                },
                                onToggleTrafficRule = { id, enabled ->
                                    tapHaptic()
                                    viewModel.setTrafficRuleEnabled(id, enabled)
                                },
                                onDeleteTrafficRule = {
                                    tapHaptic()
                                    viewModel.deleteTrafficRule(it)
                                },
                                onMoveTrafficRule = { id, offset ->
                                    tapHaptic()
                                    viewModel.moveTrafficRule(id, offset)
                                },
                                onReplaceTrafficRules = {
                                    tapHaptic()
                                    viewModel.replaceTrafficRules(it)
                                },
                                onSystemTrafficRule = { rule, enabled ->
                                    tapHaptic()
                                    viewModel.updateSystemTrafficRule(rule, enabled)
                                },
                                onRoutingSave = { tapHaptic(); viewModel.saveRouting() },
                                onLogin = { tapHaptic(); launchGoogleAuth() },
                                onLogout = {
                                    tapHaptic()
                                    if (!authWorking) scope.launch {
                                        authWorking = true
                                        runCatchingPreservingCancellation { auth.signOut() }
                                        viewModel.onLoggedOut()
                                        authWorking = false
                                    }
                                },
                                authWorking = authWorking,
                                onRefreshAccount = { tapHaptic(); viewModel.refreshAccount() },
                                onRefreshAccountDevices = {
                                    tapHaptic()
                                    viewModel.refreshAccountDevices()
                                },
                                onDeleteAccountDevice = {
                                    tapHaptic()
                                    viewModel.deleteAccountDevice(it)
                                },
                                onManageAccountDevices = {
                                    tapHaptic()
                                    requestedDestination = HomeDestination.ACCOUNT
                                },
                                onCreatePayment = { days, promoCode -> tapHaptic(); viewModel.createPayment(days, promoCode) },
                                onClaimFreeTrial = { tapHaptic(); viewModel.claimFreeTrial() },
                                onValidatePromo = viewModel::validatePromo,
                                onTelegram = { tapHaptic(); viewModel.openTelegramBinding() },
                                notificationsGranted = notificationsGranted,
                                onRequestNotifications = { settingKey ->
                                    tapHaptic()
                                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) {
                                        notificationsGranted = true
                                        settingKey?.let {
                                            viewModel.updateBooleanSetting(it, true)
                                        }
                                    } else {
                                        pendingNotificationSetting = settingKey
                                        notificationPermissionLauncher.launch(
                                            Manifest.permission.POST_NOTIFICATIONS
                                        )
                                    }
                                },
                                onBooleanSetting = { key, enabled ->
                                    tapHaptic()
                                    viewModel.updateBooleanSetting(key, enabled)
                                },
                                onSubscriptionHwidMode = {
                                    tapHaptic()
                                    viewModel.updateSubscriptionHwidMode(it)
                                },
                                onWebsiteRoutingMode = {
                                    tapHaptic()
                                    viewModel.updateWebsiteRoutingMode(it)
                                },
                                onDnsProvider = { tapHaptic(); viewModel.updateDnsProvider(it) },
                                maintenanceOperation = maintenanceOperation,
                                onCollectDiagnostics = { tapHaptic(); collectDiagnostics() },
                                onSubscriptionRefreshHours = viewModel::updateSubscriptionRefreshHours,
                                onFailoverReserves = viewModel::updateFailoverReserves,
                                onDismissError = { tapHaptic(); viewModel.dismissError() }
                        )
                    } else {
                        ProxyConfigurationEditorScreen(
                            editor = editor,
                            connectionState = state.connectionState,
                            snackbarHostState = snackbarHostState,
                            onDismiss = { tapHaptic(); viewModel.dismissConfigurationEditor() },
                            onSave = { tapHaptic(); viewModel.saveConfiguration(it) }
                        )
                    }
                }


            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (pw.idrug.connections.referral.ReferralStore(applicationContext).capture(intent.dataString)) {
            viewModel.refreshAccount()
        }
        if (pw.idrug.connections.family.FamilyInviteStore(applicationContext).capture(intent.dataString)) {
            familyInviteNonce++
            viewModel.refreshAccount()
        }
        setIntent(intent)
        requestedDestination = destinationFromIntent(intent)
        if (isPaymentReturnIntent(intent)) {
            viewModel.refreshAccount()
            viewModel.refresh()
        }
    }

    override fun onStart() {
        super.onStart()
        if (!tunnelReceiverRegistered) {
            ContextCompat.registerReceiver(
                this,
                appStateReceiver,
                IntentFilter().apply {
                    addAction(ACTION_TUNNEL_STATE_CHANGED)
                    addAction(IDrugVpnService.ACTION_RUNTIME_SETTINGS_APPLIED)
                    addAction(SubscriptionAutoUpdateScheduler.ACTION_SUBSCRIPTIONS_UPDATED)
                },
                ContextCompat.RECEIVER_NOT_EXPORTED
            )
            tunnelReceiverRegistered = true
        }
        viewModel.refresh()
        viewModel.refreshExternalSubscriptionsOnEntry()
    }

    override fun onStop() {
        viewModel.onPlayForegroundChanged(false)
        if (tunnelReceiverRegistered) {
            unregisterReceiver(appStateReceiver)
            tunnelReceiverRegistered = false
        }
        super.onStop()
    }

    override fun onResume() {
        super.onResume()
        viewModel.onPlayForegroundChanged(true)
    }

    private fun hasNotificationPermission(): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED

    private fun markConnectionNotificationPrompted(): Boolean {
        val preferences = getSharedPreferences(
            pw.idrug.connections.storage.IDrugPreferences.ENGINE, Context.MODE_PRIVATE
        )
        if (preferences.getBoolean("connectionNotificationPromptedV1", false)) return false
        return preferences.edit().putBoolean("connectionNotificationPromptedV1", true).commit()
    }

    fun onPlayLinkUnavailable() {
        postAppMessage(R.string.error_action_failed, AppMessageTone.ERROR)
    }

    private fun openExternalUrl(rawUrl: String) {
        val uri = runCatching { Uri.parse(rawUrl) }.getOrNull() ?: return
        if (uri.scheme != "https") return
        try {
            startActivity(Intent(Intent.ACTION_VIEW, uri))
        } catch (_: ActivityNotFoundException) {
            postAppMessage(R.string.no_browser_available, AppMessageTone.ERROR)
        }
    }

    private fun shareDiagnostics(file: File) {
        val archive = privateCacheFile(file, "diagnostics", ".zip") ?: run {
            postAppMessage(R.string.diagnostics_failed, AppMessageTone.ERROR)
            return
        }
        try {
            val uri = FileProvider.getUriForFile(this, "$packageName.files", archive)
            val share = Intent(Intent.ACTION_SEND)
                .setType("application/zip")
                .putExtra(Intent.EXTRA_STREAM, uri)
                .putExtra(Intent.EXTRA_SUBJECT, getString(R.string.diagnostics_share_subject))
                .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                .apply { clipData = ClipData.newRawUri("iDrug diagnostics", uri) }
            startActivity(Intent.createChooser(share, getString(R.string.diagnostics_share_title)))
        } catch (_: ActivityNotFoundException) {
            postAppMessage(R.string.diagnostics_failed, AppMessageTone.ERROR)
        } catch (_: SecurityException) {
            postAppMessage(R.string.diagnostics_failed, AppMessageTone.ERROR)
        }
    }

    private fun postAppMessage(
        text: String,
        tone: AppMessageTone
    ) {
        appMessages.tryEmit(AppMessage(text = text, tone = tone))
    }

    private fun postAppMessage(
        messageRes: Int,
        tone: AppMessageTone
    ) {
        postAppMessage(getString(messageRes), tone)
    }

    private fun privateCacheFile(file: File, directory: String, suffix: String): File? =
        runCatching {
            val expectedParent = File(cacheDir, directory).canonicalFile
            val candidate = file.canonicalFile
            candidate.takeIf {
                it.isFile &&
                    it.parentFile == expectedParent &&
                    it.name.endsWith(suffix, ignoreCase = true)
            }
        }.getOrNull()

    private fun destinationFromIntent(intent: Intent?): HomeDestination =
        if (
            intent?.getBooleanExtra(EXTRA_OPEN_ACCOUNT, false) == true ||
            isPaymentReturnIntent(intent) ||
            isFamilyInviteIntent(intent)
        ) {
            HomeDestination.ACCOUNT
        } else {
            HomeDestination.CONNECTION
        }

    private fun isPaymentReturnIntent(intent: Intent?): Boolean =
        intent?.data?.let { uri ->
            uri.scheme.equals("idrug", ignoreCase = true) &&
                uri.host.equals("payment", ignoreCase = true)
        } == true

    private fun isFamilyInviteIntent(intent: Intent?): Boolean =
        intent?.data?.let { uri ->
            uri.scheme.equals("https", ignoreCase = true) &&
                uri.host.equals("idrug.pw", ignoreCase = true) &&
                uri.path?.startsWith("/family/join/") == true
        } == true

    companion object {
        const val EXTRA_OPEN_ACCOUNT = "open_account"
        private const val ACTION_TUNNEL_STATE_CHANGED =
            "pw.idrug.connections.action.REFRESH_TUNNEL_STATES"
    }
}

enum class HomeDestination(
    val label: Int,
    val icon: ImageVector,
    val primary: Boolean
) {
    CONNECTION(R.string.home_nav_vpn, Icons.Rounded.Shield, true),
    ROUTES(R.string.home_nav_routes, Icons.Rounded.Apps, true),
    TRAFFIC_RULES(R.string.routing_rules_title, Icons.AutoMirrored.Rounded.Rule, false),
    ACCOUNT(R.string.home_nav_account, Icons.Rounded.Person, true),
    SETTINGS(R.string.home_nav_settings, Icons.Rounded.Settings, false),
    ABOUT(R.string.about_title, Icons.Rounded.Settings, false)
}

@OptIn(
    ExperimentalMaterial3Api::class,
    ExperimentalMaterial3ExpressiveApi::class
)
@Composable
private fun HomeShell(
    latencyState: kotlinx.coroutines.flow.StateFlow<LatencyTestSnapshot>,
    requestedDestination: HomeDestination,
    familyInviteNonce: Int,
    state: HomeUiState,
    snackbarHostState: SnackbarHostState,
    onNavigationHaptic: () -> Unit,
    onSelectLocation: (String) -> Unit,
    onSelectVariant: (String, String) -> Unit,
    onDeleteLocation: (String) -> Unit,
    onEditLocation: (String) -> Unit,
    onRefreshSubscription: (String) -> Unit,
    onRenameSubscription: (String, String) -> Unit,
    onChangeSubscriptionUrl: (String, String) -> Unit,
    onDeleteSubscription: (String) -> Unit,
    onSubscriptionDetailsExpansionChange: (String, Boolean) -> Unit,
    onToggle: () -> Unit,
    onAddLocation: suspend (String) -> Result<Int>,
    onRefreshLocations: () -> Unit,
    onLocationLayoutMode: (LocationLayoutMode) -> Unit,
    onTestConfiguration: (String) -> Unit,
    onTestAllConfigurations: () -> Unit,
    onCancelLatencyTests: () -> Unit,
    onLoadRouting: (String?) -> Unit,
    onRoutingMode: (pw.idrug.connections.connection.AppRoutingMode) -> Unit,
    onRoutingSearch: (String) -> Unit,
    onRoutingSelectedFilter: (Boolean) -> Unit,
    onRoutingApp: (String) -> Unit,
    onRoutingClear: () -> Unit,
    onRoutingSelectAll: () -> Unit,
    onRoutingPreset: (AppBypassPreset) -> Unit,
    onUpsertTrafficRule: (pw.idrug.connections.connection.UserTrafficRule) -> Unit,
    onToggleTrafficRule: (String, Boolean) -> Unit,
    onDeleteTrafficRule: (String) -> Unit,
    onMoveTrafficRule: (String, Int) -> Unit,
    onReplaceTrafficRules: (List<pw.idrug.connections.connection.UserTrafficRule>) -> Unit,
    onSystemTrafficRule: (SystemTrafficRule, Boolean) -> Unit,
    onRoutingSave: () -> Unit,
    onLogin: () -> Unit,
    onLogout: () -> Unit,
    authWorking: Boolean,
    onRefreshAccount: () -> Unit,
    onRefreshAccountDevices: () -> Unit,
    onDeleteAccountDevice: (String) -> Unit,
    onManageAccountDevices: () -> Unit,
    onCreatePayment: (Int, String) -> Unit,
    onClaimFreeTrial: () -> Unit,
    onValidatePromo: suspend (Int, String) -> pw.idrug.connections.account.PromoQuote,
    onTelegram: () -> Unit,
    notificationsGranted: Boolean,
    onRequestNotifications: (String?) -> Unit,
    onBooleanSetting: (String, Boolean) -> Unit,
    onSubscriptionHwidMode: (pw.idrug.connections.connection.SubscriptionHwidMode) -> Unit,
    onWebsiteRoutingMode: (WebsiteRoutingMode) -> Unit,
    onDnsProvider: (DnsProvider) -> Unit,
    maintenanceOperation: MaintenanceOperation?,
    onCollectDiagnostics: () -> Unit,
    onSubscriptionRefreshHours: (Int) -> Unit,
    onFailoverReserves: (List<String>) -> Unit,
    onDismissError: () -> Unit
) {
    var destination by rememberSaveable { mutableStateOf(requestedDestination) }
    var showCompactConnectionControl by remember { mutableStateOf(false) }
    var trafficRulesSection by remember { mutableStateOf(TrafficRulesSection.BASICS) }
    val primaryDestinations = remember { HomeDestination.entries.filter(HomeDestination::primary) }
    val destinationStateHolder = rememberSaveableStateHolder()
    val destinationEffectsSpec = MaterialTheme.motionScheme.fastEffectsSpec<Float>()
    val topAppBarScrollBehavior = key(destination) {
        TopAppBarDefaults.exitUntilCollapsedScrollBehavior()
    }
    LaunchedEffect(requestedDestination) { destination = requestedDestination }
    LaunchedEffect(destination) {
        if (destination == HomeDestination.ROUTES) {
            onLoadRouting(GLOBAL_APP_ROUTING_KEY)
        }
        if (destination == HomeDestination.TRAFFIC_RULES) {
            trafficRulesSection = TrafficRulesSection.BASICS
        }
    }
    var predictiveBackProgress by remember { mutableFloatStateOf(0f) }
    PredictiveBackHandler(enabled = destination != HomeDestination.CONNECTION) { progress ->
        var completed = false
        try {
            progress.collect { event -> predictiveBackProgress = event.progress }
            completed = true
        } finally {
            if (completed) {
                destination = when (destination) {
                    HomeDestination.ABOUT -> HomeDestination.SETTINGS
                    HomeDestination.SETTINGS -> HomeDestination.ACCOUNT
                    HomeDestination.TRAFFIC_RULES -> HomeDestination.ROUTES
                    else -> HomeDestination.CONNECTION
                }
            }
            predictiveBackProgress = 0f
        }
    }

    NavigationSuiteScaffold(
        modifier = Modifier
            .fillMaxSize()
            .graphicsLayer {
                val scale = 1f - predictiveBackProgress * 0.035f
                scaleX = scale
                scaleY = scale
                alpha = 1f - predictiveBackProgress * 0.08f
            },
        navigationSuiteItems = {
            primaryDestinations.forEach { item ->
                item(
                    selected = destination == item ||
                        (destination in listOf(HomeDestination.SETTINGS, HomeDestination.ABOUT) &&
                            item == HomeDestination.ACCOUNT) ||
                        (destination == HomeDestination.TRAFFIC_RULES &&
                            item == HomeDestination.ROUTES),
                    onClick = {
                        if (destination != item) onNavigationHaptic()
                        destination = item
                    },
                    icon = { Icon(item.icon, contentDescription = null) },
                    label = { Text(stringResource(item.label)) }
                )
            }
        }
    ) {
        Scaffold(
            modifier = Modifier
                .fillMaxSize()
                .nestedScroll(topAppBarScrollBehavior.nestedScrollConnection),
            containerColor = MaterialTheme.colorScheme.surface,
            snackbarHost = {
                    IDrugSnackbarHost(
                        hostState = snackbarHostState,
                        modifier = if (destination == HomeDestination.ROUTES) {
                            Modifier.padding(bottom = 72.dp)
                        } else {
                        Modifier
                    }
                )
            },
            topBar = {
                HomeTopBar(
                    destination = destination,
                    state = state,
                    authWorking = authWorking,
                    showCompactConnectionControl = showCompactConnectionControl,
                    trafficRulesSection = trafficRulesSection,
                    onTrafficRulesSectionChange = { trafficRulesSection = it },
                    onDestinationChange = { destination = it },
                    onNavigationHaptic = onNavigationHaptic,
                    onToggle = onToggle,
                    onLogout = onLogout,
                    scrollBehavior = topAppBarScrollBehavior
                )
            },
        ) { padding ->
            AnimatedContent(
                targetState = destination,
                contentKey = HomeDestination::name,
                transitionSpec = {
                    fadeIn(destinationEffectsSpec) togetherWith fadeOut(destinationEffectsSpec)
                },
                label = "idrug-destination",
                modifier = Modifier.fillMaxSize().padding(padding)
            ) { screen ->
                destinationStateHolder.SaveableStateProvider(screen.name) {
                    when (screen) {
                        HomeDestination.CONNECTION -> ConnectionScreen(
                            latencyState = latencyState,
                            state = state,
                            snackbarHostState = snackbarHostState,
                            onSelectLocation = onSelectLocation,
                            onSelectVariant = onSelectVariant,
                            onDeleteLocation = onDeleteLocation,
                            onEditLocation = onEditLocation,
                            onRefreshSubscription = onRefreshSubscription,
                            onRenameSubscription = onRenameSubscription,
                            onChangeSubscriptionUrl = onChangeSubscriptionUrl,
                            onDeleteSubscription = onDeleteSubscription,
                            onSubscriptionDetailsExpansionChange =
                                onSubscriptionDetailsExpansionChange,
                            onToggle = onToggle,
                            onAddLocation = onAddLocation,
                            onRefreshLocations = onRefreshLocations,
                            onLocationLayoutMode = onLocationLayoutMode,
                            onTestConfiguration = onTestConfiguration,
                            onTestAllConfigurations = onTestAllConfigurations,
                            onCancelLatencyTests = onCancelLatencyTests,
                            onManageAccountDevices = onManageAccountDevices,
                            onAccountAction = {
                                if (state.account.loggedIn) onManageAccountDevices() else onLogin()
                            },
                            onCompactControlVisibilityChange = {
                                showCompactConnectionControl = it
                            },
                            bottomContentPadding = 96.dp,
                            onDismissError = onDismissError
                        )
                        HomeDestination.ROUTES -> RoutingScreen(
                            state = state,
                            onMode = onRoutingMode,
                            onSearch = onRoutingSearch,
                            onSelectedFilter = onRoutingSelectedFilter,
                            onToggleApp = onRoutingApp,
                            onClear = onRoutingClear,
                            onSelectAll = onRoutingSelectAll,
                            onPreset = onRoutingPreset,
                            onOpenTrafficRules = {
                                onNavigationHaptic()
                                trafficRulesSection = TrafficRulesSection.BASICS
                                destination = HomeDestination.TRAFFIC_RULES
                            },
                            onSave = onRoutingSave,
                            onWebsiteRoutingMode = onWebsiteRoutingMode
                        )
                        HomeDestination.TRAFFIC_RULES -> TrafficRulesScreen(
                            rules = state.trafficRules,
                            systemRules = state.systemTrafficRules,
                            dnsProvider = state.settings.dnsProvider,
                            runtimeApply = state.runtimeApply,
                            working = state.trafficRulesWorking,
                            error = state.trafficRulesError,
                            onUpsert = onUpsertTrafficRule,
                            onToggle = onToggleTrafficRule,
                            onDelete = onDeleteTrafficRule,
                            onMove = onMoveTrafficRule,
                            onReplace = onReplaceTrafficRules,
                            onSystemRule = onSystemTrafficRule,
                            onDnsProvider = onDnsProvider,
                            providerManagedDnsTransport = state.selectedLocation?.selectedVariant?.configuration?.fullProfile != null,
                            section = trafficRulesSection
                        )
                        HomeDestination.ACCOUNT -> AccountScreen(
                            account = state.account,
                            authWorking = authWorking,
                            onLogin = onLogin,
                            onRefresh = onRefreshAccount,
                            onRefreshDevices = onRefreshAccountDevices,
                            onDeleteDevice = onDeleteAccountDevice,
                            onManageDevices = onManageAccountDevices,
                            onCreatePayment = onCreatePayment,
                            onClaimFreeTrial = onClaimFreeTrial,
                            onValidatePromo = onValidatePromo,
                            onTelegram = onTelegram,
                            bottomContentPadding = 0.dp,
                            familyInviteNonce = familyInviteNonce
                        )
                        HomeDestination.SETTINGS -> SettingsScreen(
                            settings = state.settings,
                            locations = state.locations,
                            onFailoverReserves = onFailoverReserves,
                            notificationsGranted = notificationsGranted,
                            onRequestNotifications = onRequestNotifications,
                            onBooleanSetting = onBooleanSetting,
                            onSubscriptionHwidMode = onSubscriptionHwidMode,
                            maintenanceOperation = maintenanceOperation,
                            onCollectDiagnostics = onCollectDiagnostics,
                            onSubscriptionRefreshHours = onSubscriptionRefreshHours,
                            onAbout = { destination = HomeDestination.ABOUT },
                            bottomContentPadding = 0.dp
                        )
                        HomeDestination.ABOUT -> AboutScreen()
                    }
                }
            }
        }
    }
}

@OptIn(
    ExperimentalMaterial3Api::class,
    ExperimentalMaterial3ExpressiveApi::class
)
@Composable
private fun HomeTopBar(
    destination: HomeDestination,
    state: HomeUiState,
    authWorking: Boolean,
    showCompactConnectionControl: Boolean,
    trafficRulesSection: TrafficRulesSection,
    onTrafficRulesSectionChange: (TrafficRulesSection) -> Unit,
    onDestinationChange: (HomeDestination) -> Unit,
    onNavigationHaptic: () -> Unit,
    onToggle: () -> Unit,
    onLogout: () -> Unit,
    scrollBehavior: TopAppBarScrollBehavior
) {
    val appBarColors = TopAppBarDefaults.topAppBarColors(
        containerColor = MaterialTheme.colorScheme.surface,
        scrolledContainerColor = MaterialTheme.colorScheme.surfaceContainer
    )

    if (destination == HomeDestination.ACCOUNT && state.account.loggedIn) {
        val expandedHeight = if (LocalDensity.current.fontScale >= 1.5f) 232.dp else 184.dp
        TwoRowsTopAppBar(
            title = { expanded ->
                AccountTopAppBarTitle(
                    expanded = expanded,
                    account = state.account,
                    authWorking = authWorking,
                    onLogout = onLogout
                )
            },
            actions = {
                HomeTopBarActions(
                    destination = destination,
                    state = state,
                    showCompactConnectionControl = showCompactConnectionControl,
                    onDestinationChange = onDestinationChange,
                    onNavigationHaptic = onNavigationHaptic,
                    onToggle = onToggle
                )
            },
            expandedHeight = expandedHeight,
            colors = appBarColors,
            scrollBehavior = scrollBehavior
        )
        return
    }

    if (destination == HomeDestination.TRAFFIC_RULES) {
        val expandedContainerColor = MaterialTheme.colorScheme.surface
        val collapsedContainerColor = MaterialTheme.colorScheme.surfaceContainer
        Column(
            modifier = Modifier.drawBehind {
                val fraction = FastOutLinearInEasing.transform(
                    scrollBehavior.state.collapsedFraction.coerceIn(0f, 1f)
                )
                drawRect(
                    color = lerp(
                        expandedContainerColor,
                        collapsedContainerColor,
                        fraction
                    )
                )
            }
        ) {
            MediumFlexibleTopAppBar(
                title = { HomeDestinationTitle(destination) },
                navigationIcon = {
                    HomeTopBarNavigationIcon(
                        destination = destination,
                        onDestinationChange = onDestinationChange,
                        onNavigationHaptic = onNavigationHaptic
                    )
                },
                actions = {
                    HomeTopBarActions(
                        destination = destination,
                        state = state,
                        showCompactConnectionControl = showCompactConnectionControl,
                        onDestinationChange = onDestinationChange,
                        onNavigationHaptic = onNavigationHaptic,
                        onToggle = onToggle
                    )
                },
                colors = TopAppBarDefaults.topAppBarColors(
                    containerColor = Color.Transparent,
                    scrolledContainerColor = Color.Transparent
                ),
                scrollBehavior = scrollBehavior
            )
            TrafficRulesTabRow(
                section = trafficRulesSection,
                onSectionChange = onTrafficRulesSectionChange,
                containerColor = Color.Transparent
            )
        }
        return
    }

    MediumFlexibleTopAppBar(
        title = { HomeDestinationTitle(destination) },
        navigationIcon = {
            HomeTopBarNavigationIcon(
                destination = destination,
                onDestinationChange = onDestinationChange,
                onNavigationHaptic = onNavigationHaptic
            )
        },
        actions = {
            HomeTopBarActions(
                destination = destination,
                state = state,
                showCompactConnectionControl = showCompactConnectionControl,
                onDestinationChange = onDestinationChange,
                onNavigationHaptic = onNavigationHaptic,
                onToggle = onToggle
            )
        },
        colors = appBarColors,
        scrollBehavior = scrollBehavior
    )
}

@Composable
private fun HomeDestinationTitle(destination: HomeDestination) {
    Text(
        text = when (destination) {
            HomeDestination.CONNECTION -> stringResource(R.string.home_title_connections)
            HomeDestination.ROUTES -> stringResource(R.string.home_title_routes)
            HomeDestination.TRAFFIC_RULES -> stringResource(R.string.routing_rules_title)
            HomeDestination.ACCOUNT -> stringResource(R.string.home_title_account)
            HomeDestination.SETTINGS -> stringResource(R.string.home_title_settings)
            HomeDestination.ABOUT -> stringResource(R.string.about_title)
        }
    )
}

@Composable
private fun HomeTopBarNavigationIcon(
    destination: HomeDestination,
    onDestinationChange: (HomeDestination) -> Unit,
    onNavigationHaptic: () -> Unit
) {
    if (
        destination != HomeDestination.SETTINGS &&
        destination != HomeDestination.ABOUT &&
        destination != HomeDestination.TRAFFIC_RULES
    ) {
        return
    }

    FilledTonalIconButton(
        colors = IconButtonDefaults.filledTonalIconButtonColors(
            containerColor = MaterialTheme.colorScheme.surfaceContainer,
            contentColor = MaterialTheme.colorScheme.onSurfaceVariant
        ),
        onClick = {
            onNavigationHaptic()
            onDestinationChange(
                if (destination == HomeDestination.ABOUT) {
                    HomeDestination.SETTINGS
                } else if (destination == HomeDestination.SETTINGS) {
                    HomeDestination.ACCOUNT
                } else {
                    HomeDestination.ROUTES
                }
            )
        }
    ) {
        Icon(
            Icons.AutoMirrored.Rounded.ArrowBack,
            stringResource(
                if (destination == HomeDestination.ABOUT) {
                    R.string.about_back
                } else if (destination == HomeDestination.SETTINGS) {
                    R.string.settings_back_to_profile
                } else {
                    R.string.routing_rules_back
                }
            )
        )
    }
}

@Composable
private fun RowScope.HomeTopBarActions(
    destination: HomeDestination,
    state: HomeUiState,
    showCompactConnectionControl: Boolean,
    onDestinationChange: (HomeDestination) -> Unit,
    onNavigationHaptic: () -> Unit,
    onToggle: () -> Unit
) {
    when {
        destination == HomeDestination.CONNECTION && showCompactConnectionControl -> {
            CompactConnectionAction(
                cancellable = state.connectionCancellable,
                recoveryStage = state.recoveryStage,
                stopping = state.connectionState == pw.idrug.connections.connection.ConnectionState.DISCONNECTING,
                connected = state.connected,
                working = state.working,
                automaticReconnecting = state.automaticReconnecting,
                waitingForReserve = state.waitingForReserve,
                selectedLocation = state.selectedLocation,
                onToggle = onToggle
            )
        }

        destination == HomeDestination.ACCOUNT -> {
            FilledTonalIconButton(
                colors = IconButtonDefaults.filledTonalIconButtonColors(
                    containerColor = MaterialTheme.colorScheme.surfaceContainer,
                    contentColor = MaterialTheme.colorScheme.onSurfaceVariant
                ),
                onClick = {
                    onNavigationHaptic()
                    onDestinationChange(HomeDestination.SETTINGS)
                }
            ) {
                Icon(
                    Icons.Rounded.Settings,
                    stringResource(R.string.home_open_settings)
                )
            }
        }
    }
}
