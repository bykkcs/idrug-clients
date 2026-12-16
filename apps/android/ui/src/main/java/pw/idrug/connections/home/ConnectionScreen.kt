@file:OptIn(androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class)

package pw.idrug.connections.home

import android.os.Build
import android.view.HapticFeedbackConstants
import androidx.activity.compose.PredictiveBackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ViewList
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.ContentPaste
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Edit
import androidx.compose.material.icons.rounded.ErrorOutline
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material.icons.rounded.GridView
import androidx.compose.material.icons.rounded.Link
import androidx.compose.material.icons.rounded.Lock
import androidx.compose.material.icons.rounded.Language
import androidx.compose.material.icons.rounded.MoreVert
import androidx.compose.material.icons.rounded.PowerSettingsNew
import androidx.compose.material.icons.rounded.QrCodeScanner
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Shield
import androidx.compose.material.icons.rounded.Speed
import androidx.compose.material.icons.rounded.Stop
import androidx.compose.material.icons.rounded.SupportAgent
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.FilledIconToggleButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.FilledTonalIconToggleButton
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.FloatingActionButtonMenu
import androidx.compose.material3.FloatingActionButtonMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.ToggleFloatingActionButton
import androidx.compose.material3.ToggleFloatingActionButtonDefaults.animateIcon
import pw.idrug.connections.connection.AccountSubscriptionBlockReason
import androidx.compose.material3.animateFloatingActionButton
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntSize
import kotlinx.coroutines.launch
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import kotlinx.coroutines.CancellationException
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.distinctUntilChanged
import pw.idrug.connections.connection.ConnectionRecoveryStage
import kotlinx.coroutines.flow.collect
import pw.idrug.connections.R
import pw.idrug.connections.engine.data.network.LatencyResult
import pw.idrug.connections.ui.theme.IDrugSize
import pw.idrug.connections.ui.theme.IDrugSpacing
import java.text.DateFormat
import java.util.Date
import java.util.Locale

internal data class FabScrollDecision(
    val visible: Boolean,
    val accumulatedDownPx: Int
)

internal fun resolveLocationColumnCount(
    layoutMode: LocationLayoutMode,
    availableWidthDp: Int,
    fontScale: Float
): Int {
    if (layoutMode == LocationLayoutMode.LIST || fontScale >= 1.5f) return 1
    val widthBasedColumns = when {
        availableWidthDp >= 720 -> 4
        availableWidthDp >= 480 -> 3
        else -> 2
    }
    return if (fontScale >= 1.3f) minOf(widthBasedColumns, 2) else widthBasedColumns
}

internal fun resolveFabVisibilityAfterScroll(
    currentVisible: Boolean,
    accumulatedDownPx: Int,
    previousIndex: Int,
    previousOffset: Int,
    index: Int,
    offset: Int,
    scrollInProgress: Boolean,
    hideThresholdPx: Int
): FabScrollDecision {
    if (index == 0 && offset == 0) return FabScrollDecision(true, 0)
    if (!scrollInProgress) return FabScrollDecision(currentVisible, 0)

    val delta = when {
        index > previousIndex -> hideThresholdPx
        index < previousIndex -> -hideThresholdPx
        else -> offset - previousOffset
    }
    if (delta < 0) return FabScrollDecision(true, 0)
    if (!currentVisible || delta == 0) return FabScrollDecision(currentVisible, accumulatedDownPx)

    val nextAccumulated = (accumulatedDownPx + delta).coerceAtMost(hideThresholdPx)
    return if (nextAccumulated >= hideThresholdPx) {
        FabScrollDecision(false, 0)
    } else {
        FabScrollDecision(true, nextAccumulated)
    }
}

@Suppress("DEPRECATION")
@Composable
internal fun ConnectionScreen(
    latencyState: StateFlow<LatencyTestSnapshot>,
    state: HomeUiState,
    snackbarHostState: SnackbarHostState,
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
    onManageAccountDevices: () -> Unit,
    onAccountAction: () -> Unit,
    onCompactControlVisibilityChange: (Boolean) -> Unit,
    bottomContentPadding: Dp,
    onDismissError: () -> Unit
) {
    BoxWithConstraints(
        modifier = Modifier.fillMaxSize(),
        contentAlignment = Alignment.TopCenter
    ) {
        val horizontalPadding = if (maxWidth >= 600.dp) IDrugSpacing.lg else IDrugSpacing.md
        val initiallyExpandSubscriptionDetails = maxHeight >= 600.dp
        val density = LocalDensity.current
        val availableContentWidth = minOf(maxWidth, IDrugSize.contentMaxWidth) -
            horizontalPadding * 2
        val locationColumns = resolveLocationColumnCount(
            layoutMode = state.locationLayoutMode,
            availableWidthDp = availableContentWidth.value.toInt(),
            fontScale = density.fontScale
        )
        val locationListState = rememberLazyListState()
        val fabHideThresholdPx = with(density) { IDrugSize.touchTarget.roundToPx() }
        val compactControlThresholdPx = with(density) {
            IconButtonDefaults.largeContainerSize().height.roundToPx()
        }
        var fabVisible by remember { mutableStateOf(true) }
        LaunchedEffect(locationListState, fabHideThresholdPx) {
            var previousIndex = locationListState.firstVisibleItemIndex
            var previousOffset = locationListState.firstVisibleItemScrollOffset
            var accumulatedDownPx = 0
            snapshotFlow {
                Triple(
                    locationListState.firstVisibleItemIndex,
                    locationListState.firstVisibleItemScrollOffset,
                    locationListState.isScrollInProgress
                )
            }.collect { (index, offset, scrollInProgress) ->
                val decision = resolveFabVisibilityAfterScroll(
                    currentVisible = fabVisible,
                    accumulatedDownPx = accumulatedDownPx,
                    previousIndex = previousIndex,
                    previousOffset = previousOffset,
                    index = index,
                    offset = offset,
                    scrollInProgress = scrollInProgress,
                    hideThresholdPx = fabHideThresholdPx
                )
                fabVisible = decision.visible
                accumulatedDownPx = decision.accumulatedDownPx
                previousIndex = index
                previousOffset = offset
            }
        }

        val compactControlVisible by remember(
            locationListState,
            compactControlThresholdPx
        ) {
            derivedStateOf {
                locationListState.firstVisibleItemIndex > 0 ||
                    locationListState.firstVisibleItemScrollOffset >=
                    compactControlThresholdPx
            }
        }
        val currentCompactControlCallback by rememberUpdatedState(
            onCompactControlVisibilityChange
        )
        LaunchedEffect(compactControlVisible) {
            currentCompactControlCallback(compactControlVisible)
        }
        DisposableEffect(locationListState) {
            onDispose { currentCompactControlCallback(false) }
        }

        LazyColumn(
            state = locationListState,
            modifier = Modifier
                .widthIn(max = IDrugSize.contentMaxWidth)
                .fillMaxSize()
                .selectableGroup(),
            contentPadding = PaddingValues(
                start = horizontalPadding,
                end = horizontalPadding,
                bottom = bottomContentPadding + IDrugSpacing.md
            ),
            verticalArrangement = Arrangement.Top
        ) {
            item(key = "connection-control", contentType = "connection-control") {
                ConnectionControl(
                    cancellable = state.connectionCancellable,
                    recoveryStage = state.recoveryStage,
                    stopping = state.connectionState == pw.idrug.connections.connection.ConnectionState.DISCONNECTING,
                    connected = state.connected,
                    working = state.working,
                    selectedLocation = state.selectedLocation,
                    onToggle = onToggle
                )
            }
            if (pw.idrug.connections.BuildConfig.DEBUG && (state.connectionHealth.checkedAtMillis != null || state.connectionHealth.history.isNotEmpty())) {
                item(key = "connection-quality", contentType = "connection-quality") {
                    ConnectionQuality(state.connectionHealth, state.connected)
                }
            }
            item(key = "locations-header", contentType = "locations-header") {
                val headerFlow = remember(latencyState) {
                    latencyState.map { it.sweep to it.activeTests.isNotEmpty() }.distinctUntilChanged()
                }
                val header by headerFlow.collectAsStateWithLifecycle(
                    initialValue = null to false
                )
                SectionHeader(
                    title = stringResource(R.string.home_locations),
                    refreshing = state.locationsWorking,
                    refreshEnabled = state.account.loggedIn,
                    onRefresh = onRefreshLocations,
                    locationLayoutMode = state.locationLayoutMode,
                    onLocationLayoutMode = onLocationLayoutMode,
                    sweep = header.first,
                    configurationCount = state.locations.sumOf { it.variants.size },
                    latencyEnabled = !header.second,
                    onTestLatency = onTestAllConfigurations,
                    onCancelLatency = onCancelLatencyTests,
                    modifier = Modifier.padding(bottom = IDrugSpacing.md)
                )
            }
            val accountBlock = state.locations.firstOrNull {
                it.accountBlockReason != null
            }?.accountBlockReason
            if (accountBlock != null) {
                item(key = "saved-subscription-access", contentType = "account-notice") {
                    val title = when {
                        accountBlock == AccountSubscriptionBlockReason.RENEW_REQUIRED ->
                            R.string.saved_subscription_renew_title
                        state.account.loggedIn -> R.string.saved_subscription_other_account_title
                        else -> R.string.saved_subscription_sign_in_title
                    }
                    val body = when {
                        accountBlock == AccountSubscriptionBlockReason.RENEW_REQUIRED ->
                            R.string.saved_subscription_renew_body
                        state.account.loggedIn -> R.string.saved_subscription_other_account_body
                        else -> R.string.saved_subscription_sign_in_body
                    }
                    val actionLabel = when {
                        accountBlock == AccountSubscriptionBlockReason.RENEW_REQUIRED ->
                            R.string.saved_subscription_renew_action
                        state.account.loggedIn -> R.string.saved_subscription_open_account
                        else -> R.string.saved_subscription_sign_in_action
                    }
                    Surface(
                        shape = MaterialTheme.shapes.extraLarge,
                        color = MaterialTheme.colorScheme.errorContainer,
                        contentColor = MaterialTheme.colorScheme.onErrorContainer,
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(bottom = IDrugSpacing.md)
                            .semantics { liveRegion = LiveRegionMode.Polite }
                    ) {
                        Column(
                            modifier = Modifier.padding(IDrugSpacing.md),
                            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
                        ) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
                            ) {
                                Icon(Icons.Rounded.Lock, contentDescription = null)
                                Text(
                                    stringResource(title),
                                    modifier = Modifier.semantics { heading() },
                                    style = MaterialTheme.typography.titleMedium
                                )
                            }
                            Text(stringResource(body), style = MaterialTheme.typography.bodyMedium)
                            FilledTonalButton(
                                onClick = onAccountAction,
                                modifier = Modifier
                                    .align(Alignment.End)
                                    .heightIn(min = IDrugSize.touchTarget),
                                colors = ButtonDefaults.filledTonalButtonColors(
                                    containerColor = MaterialTheme.colorScheme.onErrorContainer,
                                    contentColor = MaterialTheme.colorScheme.errorContainer
                                )
                            ) {
                                Text(stringResource(actionLabel))
                            }
                        }
                    }
                }
            }
            state.account.subscriptionAction?.let { action ->
                item(key = "account-subscription-action") {
                    AccountSubscriptionActionCard(
                        action = action,
                        actionLabel = stringResource(
                            R.string.account_devices_manage_online
                        ),
                        onAction = onManageAccountDevices,
                        modifier = Modifier.padding(bottom = IDrugSpacing.md)
                    )
                }
            }
        
            item {
                ConnectionErrorSlot(
                    visible = !state.error.isNullOrBlank(),
                    message = state.error.orEmpty(),
                    onDismiss = onDismissError,
                    modifier = Modifier.padding(bottom = IDrugSpacing.md)
                )
            }
        
            when {
                state.loading -> item {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .height(136.dp)
                            .padding(bottom = IDrugSpacing.md),
                        contentAlignment = Alignment.Center
                    ) {
                        LoadingIndicator()
                    }
                }
        
                state.protocolSections.isEmpty() -> item {
                    EmptyConnections(Modifier.padding(bottom = IDrugSpacing.md))
                }
        
                else -> {
                    state.idrugSubscription?.let { subscription ->
                        item(key = "idrug-subscription-summary") {
                            SubscriptionDetails(
                                subscription = subscription,
                                expanded = state.subscriptionDetailsExpansion[subscription.id]
                                    ?: initiallyExpandSubscriptionDetails,
                                onExpandedChange = { expanded ->
                                    onSubscriptionDetailsExpansionChange(
                                        subscription.id,
                                        expanded
                                    )
                                },
                                modifier = Modifier.padding(bottom = IDrugSpacing.lg)
                            )
                        }
                    }
                    protocolSectionItems(
                        keyPrefix = "idrug",
                        selectionEnabled = !state.working,
                        sections = state.idrugProtocolSections,
                        enabled = !state.working && !state.locationsWorking,
                        onSelectLocation = onSelectLocation,
                        onSelectVariant = onSelectVariant,
                        onDeleteLocation = onDeleteLocation,
                        onEditLocation = onEditLocation,
                        locationLayoutMode = state.locationLayoutMode,
                        columns = locationColumns,
                        latencyState = latencyState,
                        onTestConfiguration = onTestConfiguration
                    )
                    if (state.externalSubscriptions.isNotEmpty()) {
                        item(key = "other-subscriptions-title") {
                            Text(
                                text = stringResource(R.string.home_other_subscriptions),
                                style = MaterialTheme.typography.headlineSmall,
                                modifier = Modifier
                                    .padding(top = IDrugSpacing.sm)
                                    .padding(bottom = IDrugSpacing.md)
                                    .semantics { heading() }
                            )
                        }
                    }
                    state.externalSubscriptions.forEach { subscription ->
                        item(key = "subscription-header-${subscription.id}") {
                            ExternalSubscriptionHeader(
                                subscription = subscription,
                                enabled = !state.working && !state.locationsWorking,
                                onRefresh = { onRefreshSubscription(subscription.id) },
                                onRename = { onRenameSubscription(subscription.id, it) },
                                onChangeUrl = {
                                    onChangeSubscriptionUrl(subscription.id, it)
                                },
                                onDelete = { onDeleteSubscription(subscription.id) },
                                detailsExpanded =
                                    state.subscriptionDetailsExpansion[subscription.id]
                                        ?: initiallyExpandSubscriptionDetails,
                                onDetailsExpandedChange = { expanded ->
                                    onSubscriptionDetailsExpansionChange(
                                        subscription.id,
                                        expanded
                                    )
                                },
                                modifier = Modifier.padding(bottom = IDrugSpacing.md)
                            )
                        }
                        protocolSectionItems(
                            keyPrefix = "subscription-${subscription.id}",
                            selectionEnabled = !state.working && !subscription.refreshing,
                            sections = subscription.protocolSections,
                            enabled = !state.working && !state.locationsWorking &&
                                !subscription.refreshing,
                            onSelectLocation = onSelectLocation,
                            onSelectVariant = onSelectVariant,
                            onDeleteLocation = onDeleteLocation,
                            onEditLocation = onEditLocation,
                            locationLayoutMode = state.locationLayoutMode,
                            columns = locationColumns,
                            latencyState = latencyState,
                            onTestConfiguration = onTestConfiguration
                        )
                    }
                    if (state.manualProtocolSections.isNotEmpty()) {
                        item(key = "other-connections-title") {
                            Text(
                                text = stringResource(R.string.home_other_connections),
                                style = MaterialTheme.typography.headlineSmall,
                                modifier = Modifier
                                    .padding(top = IDrugSpacing.sm)
                                    .padding(bottom = IDrugSpacing.md)
                                    .semantics { heading() }
                            )
                        }
                    }
                    protocolSectionItems(
                        keyPrefix = "manual",
                        selectionEnabled = !state.working,
                        sections = state.manualProtocolSections,
                        enabled = !state.working && !state.locationsWorking,
                        onSelectLocation = onSelectLocation,
                        onSelectVariant = onSelectVariant,
                        onDeleteLocation = onDeleteLocation,
                        onEditLocation = onEditLocation,
                        locationLayoutMode = state.locationLayoutMode,
                        columns = locationColumns,
                        latencyState = latencyState,
                        onTestConfiguration = onTestConfiguration
                    )
                }
            }
        }
        ConnectionFabMenu(
            visible = fabVisible,
            locationsWorking = state.locationsWorking,
            snackbarHostState = snackbarHostState,
            onAddLocation = onAddLocation,
            modifier = Modifier
                .align(Alignment.BottomEnd)
                .padding(horizontal = horizontalPadding, vertical = IDrugSpacing.md)
        )
    }
}

@Composable
private fun ConnectionErrorSlot(
    visible: Boolean,
    message: String,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier
) {
    AnimatedVisibility(
        visible = visible,
        enter = fadeIn(),
        exit = fadeOut(),
        modifier = modifier
    ) {
        ConnectionError(message = message, onDismiss = onDismiss)
    }
}

@Suppress("DEPRECATION")
@Composable
internal fun ConnectionFabMenu(
    visible: Boolean,
    locationsWorking: Boolean,
    snackbarHostState: SnackbarHostState,
    onAddLocation: suspend (String) -> Result<Int>,
    modifier: Modifier = Modifier
) {
    // A FAB menu is transient UI: it must close when the destination leaves composition
    // instead of being restored open when the user comes back to the Connections tab.
    var expanded by remember { mutableStateOf(false) }
    var scannerWorking by remember { mutableStateOf(false) }
    var importWorking by remember { mutableStateOf(false) }
    val context = LocalContext.current
    val resources = LocalResources.current
    val clipboard = LocalClipboardManager.current
    val scope = rememberCoroutineScope()
    val scannerErrorMessage = stringResource(R.string.home_scanner_error)
    val clipboardEmptyMessage = stringResource(R.string.home_clipboard_empty)
    val scanner = remember(context) {
        val options = GmsBarcodeScannerOptions.Builder()
            .setBarcodeFormats(Barcode.FORMAT_QR_CODE)
            .enableAutoZoom()
            .build()
        GmsBarcodeScanning.getClient(context, options)
    }

    fun showMessage(text: String, tone: AppMessageTone) {
        scope.launch {
            snackbarHostState.showAppMessage(AppMessage(text = text, tone = tone))
        }
    }

    fun importImmediately(rawValue: String) {
        if (rawValue.isBlank()) {
            showMessage(clipboardEmptyMessage, AppMessageTone.WARNING)
            return
        }
        if (importWorking || locationsWorking) return
        scope.launch {
            importWorking = true
            try {
                onAddLocation(rawValue)
                    .onSuccess { count ->
                        showMessage(
                            resources.getQuantityString(
                                R.plurals.home_imported_profiles,
                                count,
                                count,
                            ),
                            AppMessageTone.SUCCESS,
                        )
                    }
                    .onFailure { failure ->
                        showMessage(
                            failure.message ?: scannerErrorMessage,
                            AppMessageTone.ERROR
                        )
                    }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: Throwable) {
                showMessage(
                    failure.message ?: scannerErrorMessage,
                    AppMessageTone.ERROR
                )
            } finally {
                importWorking = false
            }
        }
    }

    fun startScanner() {
        if (locationsWorking || scannerWorking || importWorking) return
        scannerWorking = true
        scanner.startScan()
            .addOnSuccessListener { barcode ->
                scannerWorking = false
                val value = barcode.rawValue.orEmpty()
                if (value.isBlank()) {
                    showMessage(scannerErrorMessage, AppMessageTone.WARNING)
                } else {
                    importImmediately(value)
                }
            }
            .addOnCanceledListener { scannerWorking = false }
            .addOnFailureListener {
                scannerWorking = false
                showMessage(scannerErrorMessage, AppMessageTone.ERROR)
            }
    }

    PredictiveBackHandler(enabled = expanded) { progress ->
        var completed = false
        try {
            progress.collect { }
            completed = true
        } finally {
            if (completed) expanded = false
        }
    }

    FloatingActionButtonMenu(
        expanded = expanded,
        modifier = modifier.animateFloatingActionButton(
            visible = visible || expanded,
            alignment = Alignment.BottomEnd
        ),
        button = {
            ToggleFloatingActionButton(
                checked = expanded,
                onCheckedChange = {
                    if (!scannerWorking && !importWorking && !locationsWorking) {
                        expanded = it
                    }
                },
            ) {
                Icon(
                    imageVector = if (expanded) Icons.Rounded.Close else Icons.Rounded.Add,
                    contentDescription = stringResource(
                        if (expanded) R.string.dismiss else R.string.home_add_profile
                    ),
                    modifier = Modifier.animateIcon({ checkedProgress })
                )
            }
        },
    ) {
        FloatingActionButtonMenuItem(
            onClick = {
                expanded = false
                startScanner()
            },
            text = { Text(stringResource(R.string.home_scan_qr)) },
            icon = { Icon(Icons.Rounded.QrCodeScanner, contentDescription = null) },
        )
        FloatingActionButtonMenuItem(
            onClick = {
                expanded = false
                importImmediately(clipboard.getText()?.text.orEmpty())
            },
            text = { Text(stringResource(R.string.home_from_clipboard)) },
            icon = { Icon(Icons.Rounded.ContentPaste, contentDescription = null) },
        )
    }
}

private fun LazyListScope.protocolSectionItems(
    selectionEnabled: Boolean,
    keyPrefix: String,
    sections: List<ProtocolSectionUi>,
    enabled: Boolean,
    onSelectLocation: (String) -> Unit,
    onSelectVariant: (String, String) -> Unit,
    onDeleteLocation: (String) -> Unit,
    onEditLocation: (String) -> Unit,
    locationLayoutMode: LocationLayoutMode,
    columns: Int,
    latencyState: StateFlow<LatencyTestSnapshot>,
    onTestConfiguration: (String) -> Unit
) {
    sections.forEach { section ->
        val sectionKey = "$keyPrefix-protocol-${section.sectionKey}"
        item(key = "$sectionKey-title", contentType = "protocol-title") {
            Text(
                text = section.title,
                style = MaterialTheme.typography.titleMedium,
                color = MaterialTheme.colorScheme.primary,
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(
                        start = IDrugSpacing.xs,
                        top = IDrugSpacing.xxs,
                        bottom = IDrugSpacing.xs
                    )
                    .semantics { heading() },
                maxLines = 2,
                overflow = TextOverflow.Ellipsis
            )
        }
        val rows = section.locations.chunked(columns)
        rows.forEachIndexed { rowIndex, rowLocations ->
            item(
                key = "$sectionKey-row-${rowLocations.joinToString("-") { it.id }}",
                contentType = "protocol-row"
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(
                            bottom = if (rowIndex == rows.lastIndex) {
                                IDrugSpacing.md
                            } else {
                                IDrugSpacing.xs
                            }
                        ),
                    horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
                ) {
                    rowLocations.forEach { location ->
                        LocationCard(
                            selectionEnabled = selectionEnabled,
                            location = location,
                            enabled = enabled,
                            onClick = { onSelectLocation(location.id) },
                            onVariant = { onSelectVariant(location.id, it) },
                            onDelete = if (location.deletable) {
                                { onDeleteLocation(location.id) }
                            } else {
                                null
                            },
                            onEdit = { onEditLocation(location.id) },
                            layoutMode = if (columns == 1) {
                                LocationLayoutMode.LIST
                            } else {
                                locationLayoutMode
                            },
                            latencyState = latencyState,
                            onTest = onTestConfiguration,
                            modifier = Modifier.weight(1f)
                        )
                    }
                    repeat(columns - rowLocations.size) {
                        Box(modifier = Modifier.weight(1f))
                    }
                }
            }
        }
    }
}

@Immutable
private data class VariantLatencyUi(
    val configurationId: String,
    val result: LatencyResult?
)

@Immutable
private data class LocationLatencyUi(
    val selected: LatencyResult?,
    val variants: List<VariantLatencyUi>
) {
    fun resultFor(configurationId: String): LatencyResult? =
        variants.firstOrNull { it.configurationId == configurationId }?.result
}

private fun locationLatency(
    location: ConnectionLocationUi,
    snapshot: LatencyTestSnapshot
): LocationLatencyUi {
    fun result(id: String): LatencyResult? =
        if (id in snapshot.activeTests) LatencyResult.Testing else snapshot.results[id]
    return LocationLatencyUi(
        selected = result(location.selectedVariantId),
        variants = location.variants.map { VariantLatencyUi(it.id, result(it.id)) }
    )
}

@Composable
private fun ExternalSubscriptionHeader(
    subscription: ExternalSubscriptionUi,
    enabled: Boolean,
    onRefresh: () -> Unit,
    onRename: (String) -> Unit,
    onChangeUrl: (String) -> Unit,
    onDelete: () -> Unit,
    detailsExpanded: Boolean,
    onDetailsExpandedChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier
) {
    var menuExpanded by remember { mutableStateOf(false) }
    var renameOpen by remember { mutableStateOf(false) }
    var urlOpen by remember { mutableStateOf(false) }
    var deleteOpen by remember { mutableStateOf(false) }
    val actionContent: @Composable () -> Unit = {
        FilledTonalIconButton(
            onClick = onRefresh,
            enabled = enabled && !subscription.refreshing
        ) {
            if (subscription.refreshing) {
                LoadingIndicator(Modifier.size(20.dp))
            } else {
                Icon(Icons.Rounded.Refresh, stringResource(R.string.subscription_refresh))
            }
        }
        Box {
            FilledTonalIconButton(onClick = { menuExpanded = true }, enabled = enabled) {
                Icon(Icons.Rounded.MoreVert, stringResource(R.string.subscription_edit))
            }
            DropdownMenu(expanded = menuExpanded, onDismissRequest = { menuExpanded = false }) {
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.subscription_rename)) },
                    leadingIcon = { Icon(Icons.Rounded.Edit, contentDescription = null) },
                    onClick = { menuExpanded = false; renameOpen = true }
                )
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.subscription_change_url)) },
                    leadingIcon = { Icon(Icons.Rounded.Link, contentDescription = null) },
                    onClick = { menuExpanded = false; urlOpen = true }
                )
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.subscription_delete)) },
                    leadingIcon = { Icon(Icons.Rounded.Delete, contentDescription = null) },
                    onClick = { menuExpanded = false; deleteOpen = true }
                )
            }
        }
    }
    Column(modifier = modifier.fillMaxWidth()) {
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val stackActions = maxWidth < 300.dp || LocalDensity.current.fontScale >= 1.3f
            if (stackActions) {
                Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)) {
                    ExternalSubscriptionIdentity(
                        subscription = subscription,
                        modifier = Modifier.fillMaxWidth()
                    )
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(
                            IDrugSpacing.xs,
                            Alignment.End
                        )
                    ) {
                        actionContent()
                    }
                }
            } else {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
                ) {
                    ExternalSubscriptionIdentity(
                        subscription = subscription,
                        modifier = Modifier.weight(1f)
                    )
                    actionContent()
                }
            }
        }
        subscription.lastRefreshFailureAt?.let { failedAt ->
            Surface(
                color = MaterialTheme.colorScheme.errorContainer,
                contentColor = MaterialTheme.colorScheme.onErrorContainer,
                shape = MaterialTheme.shapes.medium,
                modifier = Modifier.fillMaxWidth().padding(top = IDrugSpacing.sm)
            ) {
                Text(
                    stringResource(R.string.subscription_refresh_retained_warning,
                        DateFormat.getDateTimeInstance(DateFormat.SHORT, DateFormat.SHORT).format(Date(failedAt))),
                    style = MaterialTheme.typography.bodyMedium,
                    modifier = Modifier.padding(IDrugSpacing.md)
                )
            }
        }
        SubscriptionDetails(
            subscription = subscription,
            expanded = detailsExpanded,
            onExpandedChange = onDetailsExpandedChange,
            modifier = Modifier.padding(top = IDrugSpacing.sm)
        )
    }
    if (renameOpen) {
        SubscriptionTextDialog(
            title = stringResource(R.string.subscription_rename),
            value = subscription.title,
            label = stringResource(R.string.editor_name),
            onDismiss = { renameOpen = false },
            onConfirm = { value -> renameOpen = false; onRename(value) }
        )
    }
    if (urlOpen) {
        SubscriptionTextDialog(
            title = stringResource(R.string.subscription_change_url),
            value = subscription.url,
            label = stringResource(R.string.subscription_url),
            validate = { text -> text.startsWith("https://") && text.length > "https://".length },
            error = stringResource(R.string.error_https_url),
            onDismiss = { urlOpen = false },
            onConfirm = { value -> urlOpen = false; onChangeUrl(value) }
        )
    }
    if (deleteOpen) {
        AlertDialog(
            onDismissRequest = { deleteOpen = false },
            title = { Text(stringResource(R.string.subscription_delete_title, subscription.title)) },
            text = { Text(stringResource(R.string.subscription_delete_support)) },
            confirmButton = {
                TextButton(onClick = { deleteOpen = false; onDelete() }) {
                    Text(stringResource(R.string.subscription_delete), color = MaterialTheme.colorScheme.error)
                }
            },
            dismissButton = {
                TextButton(onClick = { deleteOpen = false }) { Text(stringResource(R.string.cancel)) }
            }
        )
    }
}

@Composable
private fun ExternalSubscriptionIdentity(
    subscription: ExternalSubscriptionUi,
    modifier: Modifier = Modifier
) {
    Column(
        modifier = modifier,
        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
    ) {
        Text(
            text = subscription.title,
            style = MaterialTheme.typography.titleLarge,
            maxLines = 3,
            overflow = TextOverflow.Ellipsis,
            modifier = Modifier.semantics { heading() }
        )
        Text(
            text = subscription.url,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis
        )
    }
}

@Composable
private fun SubscriptionDetails(
    subscription: ExternalSubscriptionUi,
    expanded: Boolean,
    onExpandedChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier
) {
    val usedBytes = (subscription.upload ?: 0L) + (subscription.download ?: 0L)
    val totalBytes = subscription.total
    val trafficKnown = subscription.upload != null || subscription.download != null ||
        subscription.total != null
    val progress = totalBytes?.takeIf { it > 0L }
        ?.let { (usedBytes.toFloat() / it.toFloat()).coerceIn(0f, 1f) }
    val trafficText = when {
        !trafficKnown -> stringResource(R.string.subscription_traffic_unknown)
        totalBytes != null && totalBytes > 0L -> stringResource(
            R.string.subscription_traffic_limited,
            formatTraffic(usedBytes),
            formatTraffic(totalBytes)
        )
        else -> stringResource(
            R.string.subscription_traffic_unlimited,
            formatTraffic(usedBytes)
        )
    }
    val expiryText = subscription.expire?.takeIf { it > 0L }?.let { timestamp ->
        stringResource(
            R.string.subscription_expires,
            DateFormat.getDateInstance(DateFormat.MEDIUM).format(Date(timestamp))
        )
    }
    val details = listOfNotNull(subscription.announce, subscription.description)
        .map(String::trim).filter(String::isNotEmpty).distinct().joinToString("\n\n")
    val detailsExpanded = expanded && details.isNotEmpty()
    val detailsState = stringResource(
        if (detailsExpanded) R.string.subscription_details_expanded
        else R.string.subscription_details_collapsed
    )
    val spatialSpec = MaterialTheme.motionScheme.defaultSpatialSpec<IntSize>()
    val effectsSpec = MaterialTheme.motionScheme.fastEffectsSpec<Float>()
    val chevronRotation by animateFloatAsState(
        targetValue = if (detailsExpanded) 180f else 0f,
        animationSpec = MaterialTheme.motionScheme.defaultSpatialSpec(),
        label = "subscription-details-chevron"
    )
    // Plain service information. Purchase and Telegram actions live in the
    // account screen and obtain a fresh RU authorization before opening a URL.
    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        contentColor = MaterialTheme.colorScheme.onSurface
    ) {
        Column(
            modifier = Modifier.padding(IDrugSpacing.md)
        ) {
            if (details.isNotEmpty()) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = IDrugSize.touchTarget),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
                ) {
                    Text(
                        text = stringResource(R.string.subscription_details),
                        style = MaterialTheme.typography.titleMedium,
                        modifier = Modifier.weight(1f)
                    )
                    FilledTonalIconToggleButton(
                        checked = detailsExpanded,
                        onCheckedChange = onExpandedChange,
                        modifier = Modifier
                            .size(IDrugSize.touchTarget)
                            .semantics {
                                stateDescription = detailsState
                            },
                        shapes = IconButtonDefaults.toggleableShapes(
                            shape = IconButtonDefaults.smallRoundShape,
                            pressedShape = IconButtonDefaults.smallPressedShape,
                            checkedShape = IconButtonDefaults.smallSelectedSquareShape
                        )
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.ExpandMore,
                            contentDescription = stringResource(
                                if (detailsExpanded) R.string.subscription_hide_details
                                else R.string.subscription_show_details
                            ),
                            modifier = Modifier
                                .size(24.dp)
                                .graphicsLayer { rotationZ = chevronRotation }
                        )
                    }
                }
                Spacer(Modifier.height(IDrugSpacing.sm))
            }
            FlowRow(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
            ) {
                Text(trafficText, style = MaterialTheme.typography.labelLarge)
                expiryText?.let {
                    Text(
                        it,
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
            }
            progress?.let { value ->
                Spacer(Modifier.height(IDrugSpacing.sm))
                LinearProgressIndicator(
                    progress = { value },
                    modifier = Modifier.fillMaxWidth(),
                    color = MaterialTheme.colorScheme.primary,
                    trackColor = MaterialTheme.colorScheme.surfaceContainerHighest
                )
            }
            AnimatedVisibility(
                visible = detailsExpanded,
                enter = expandVertically(
                    animationSpec = spatialSpec,
                    expandFrom = Alignment.Top
                ) + fadeIn(effectsSpec),
                exit = shrinkVertically(
                    animationSpec = spatialSpec,
                    shrinkTowards = Alignment.Top
                ) + fadeOut(effectsSpec)
            ) {
                Text(
                    text = details,
                    modifier = Modifier.padding(top = IDrugSpacing.sm),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
        }
    }
}

private fun formatTraffic(bytes: Long): String {
    val gibibytes = bytes.coerceAtLeast(0L).toDouble() / (1024.0 * 1024.0 * 1024.0)
    return String.format(Locale.getDefault(), "%.1f GB", gibibytes)
}

@Composable
private fun SubscriptionTextDialog(
    title: String,
    value: String,
    label: String,
    validate: (String) -> Boolean = { it.isNotBlank() },
    error: String = stringResource(R.string.error_required),
    onDismiss: () -> Unit,
    onConfirm: (String) -> Unit
) {
    var text by remember(value) { mutableStateOf(value) }
    var touched by remember { mutableStateOf(false) }
    val hasError = touched && !validate(text.trim())
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = {
            OutlinedTextField(
                value = text,
                onValueChange = { text = it; touched = true },
                label = { Text(label) },
                isError = hasError,
                supportingText = { if (hasError) Text(error) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth()
            )
        },
        confirmButton = {
            TextButton(onClick = {
                touched = true
                if (validate(text.trim())) onConfirm(text.trim())
            }) { Text(stringResource(R.string.save)) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.cancel)) }
        }
    )
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun ConnectionControl(
    cancellable: Boolean,
    recoveryStage: ConnectionRecoveryStage,
    stopping: Boolean,
    connected: Boolean,
    working: Boolean,
    selectedLocation: ConnectionLocationUi?,
    onToggle: () -> Unit,
    modifier: Modifier = Modifier
) {
    val view = LocalView.current
    val statusText = when {
        stopping -> stringResource(R.string.connection_stopping)
        recoveryStage == ConnectionRecoveryStage.WAITING_NETWORK -> stringResource(R.string.connection_waiting_network)
        recoveryStage == ConnectionRecoveryStage.CHECKING_RESERVE -> stringResource(R.string.connection_checking_reserve)
        recoveryStage == ConnectionRecoveryStage.RECONNECTING -> stringResource(R.string.failover_reconnecting)
        working -> stringResource(R.string.home_status_working)
        connected -> stringResource(R.string.health_tunnel_enabled)
        else -> stringResource(R.string.home_status_not_protected)
    }
    val actionText = stringResource(
        when {
            stopping -> R.string.connection_stopping
            cancellable -> R.string.cancel
            connected -> R.string.home_disconnect
            else -> R.string.home_connect
        }
    )
    val buttonEffectsSpec = MaterialTheme.motionScheme.fastEffectsSpec<Float>()

    Column(
        modifier = modifier.fillMaxWidth().padding(vertical = IDrugSpacing.md),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.md)
    ) {
        ConnectionStatusPill(
            connected = connected && recoveryStage == ConnectionRecoveryStage.NONE && !cancellable,
            working = working || recoveryStage != ConnectionRecoveryStage.NONE,
            text = statusText
        )
        FilledIconToggleButton(
            checked = connected,
            onCheckedChange = {
                view.performHapticFeedback(
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        HapticFeedbackConstants.CONFIRM
                    } else {
                        HapticFeedbackConstants.VIRTUAL_KEY
                    }
                )
                onToggle()
            },
            enabled = !stopping && (cancellable || (!working && (connected || selectedLocation?.blocked == false))),
            modifier = Modifier
                .size(IconButtonDefaults.largeContainerSize())
                .semantics {
                    stateDescription = statusText
                },
            shapes = IconButtonDefaults.toggleableShapes(
                shape = IconButtonDefaults.largeSquareShape,
                pressedShape = IconButtonDefaults.largePressedShape,
                checkedShape = IconButtonDefaults.largeRoundShape
            ),
            colors = IconButtonDefaults.filledIconToggleButtonColors(
                containerColor = MaterialTheme.colorScheme.surfaceContainerHighest,
                contentColor = MaterialTheme.colorScheme.onSurface,
                checkedContainerColor = MaterialTheme.colorScheme.primary,
                checkedContentColor = MaterialTheme.colorScheme.onPrimary
            )
        ) {
            AnimatedContent(
                targetState = working,
                transitionSpec = {
                    fadeIn(buttonEffectsSpec) togetherWith fadeOut(buttonEffectsSpec)
                },
                label = "vpn-control-state"
            ) { working ->
                if (working && !cancellable) {
                    LoadingIndicator(
                        modifier = Modifier.size(IconButtonDefaults.largeIconSize),
                        color = if (connected) {
                            MaterialTheme.colorScheme.onPrimary
                        } else {
                            MaterialTheme.colorScheme.onSurface
                        }
                    )
                } else {
                    Icon(
                        imageVector = if (cancellable) Icons.Rounded.Stop else Icons.Rounded.PowerSettingsNew,
                        contentDescription = actionText,
                        modifier = Modifier.size(IconButtonDefaults.largeIconSize)
                    )
                }
            }
        }
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
        ) {
            Text(
                text = actionText,
                style = MaterialTheme.typography.headlineSmall
            )
            if (selectedLocation == null) {
                Text(
                    text = stringResource(R.string.home_choose_location),
                    style = MaterialTheme.typography.bodyLarge,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            } else {
                Text(
                    text = "${selectedLocation.emoji} ${selectedLocation.title}",
                    style = MaterialTheme.typography.titleMedium,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun CompactConnectionAction(
    cancellable: Boolean,
    recoveryStage: ConnectionRecoveryStage,
    stopping: Boolean,
    connected: Boolean,
    working: Boolean,
    selectedLocation: ConnectionLocationUi?,
    onToggle: () -> Unit,
    modifier: Modifier = Modifier
) {
    val view = LocalView.current
    val statusText = when {
        stopping -> stringResource(R.string.connection_stopping)
        recoveryStage == ConnectionRecoveryStage.WAITING_NETWORK -> stringResource(R.string.connection_waiting_network)
        recoveryStage == ConnectionRecoveryStage.CHECKING_RESERVE -> stringResource(R.string.connection_checking_reserve)
        recoveryStage == ConnectionRecoveryStage.RECONNECTING -> stringResource(R.string.failover_reconnecting)
        working -> stringResource(R.string.home_status_working)
        connected -> stringResource(R.string.health_tunnel_enabled)
        else -> stringResource(R.string.home_status_not_protected)
    }
    val actionText = stringResource(
        when {
            stopping -> R.string.connection_stopping
            cancellable -> R.string.cancel
            connected -> R.string.home_disconnect
            else -> R.string.home_connect
        }
    )
    val effectsSpec = MaterialTheme.motionScheme.fastEffectsSpec<Float>()

    Box(modifier = modifier.size(IDrugSize.touchTarget)) {
        FilledTonalIconButton(
            onClick = {
                view.performHapticFeedback(
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                        HapticFeedbackConstants.CONFIRM
                    } else {
                        HapticFeedbackConstants.VIRTUAL_KEY
                    }
                )
                onToggle()
            },
            enabled = !stopping && (cancellable || (!working && (connected || selectedLocation?.blocked == false))),
            modifier = Modifier
                .align(Alignment.Center)
                .semantics { stateDescription = statusText }
        ) {
            AnimatedContent(
                targetState = working,
                transitionSpec = {
                    fadeIn(effectsSpec) togetherWith fadeOut(effectsSpec)
                },
                label = "compact-vpn-control-state"
            ) { applying ->
                if (applying && !cancellable) {
                    LoadingIndicator(modifier = Modifier.size(20.dp))
                } else {
                    Icon(
                        imageVector = if (connected || cancellable) {
                            Icons.Rounded.Stop
                        } else {
                            Icons.Rounded.PowerSettingsNew
                        },
                        contentDescription = actionText
                    )
                }
            }
        }
        Surface(
            modifier = Modifier
                .align(Alignment.TopEnd)
                .size(12.dp),
            shape = CircleShape,
            color = when {
                working -> MaterialTheme.colorScheme.tertiary
                connected -> MaterialTheme.colorScheme.primary
                else -> MaterialTheme.colorScheme.outline
            },
            border = BorderStroke(2.dp, MaterialTheme.colorScheme.surface)
        ) {}
    }
}

@Composable
private fun ConnectionStatusPill(connected: Boolean, working: Boolean, text: String) {
    val content = when {
        working -> MaterialTheme.colorScheme.tertiary
        connected -> MaterialTheme.colorScheme.primary
        else -> MaterialTheme.colorScheme.onSurfaceVariant
    }
    Row(
        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
    ) {
        Icon(
            imageVector = if (connected) Icons.Rounded.CheckCircle else Icons.Rounded.Shield,
            contentDescription = null,
            tint = content,
            modifier = Modifier.size(18.dp)
        )
        Text(text = text, style = MaterialTheme.typography.labelLarge, color = content)
    }
}

@Composable
private fun SectionHeader(
    title: String,
    refreshing: Boolean,
    refreshEnabled: Boolean,
    onRefresh: () -> Unit,
    locationLayoutMode: LocationLayoutMode,
    onLocationLayoutMode: (LocationLayoutMode) -> Unit,
    sweep: LatencySweepUiState?,
    configurationCount: Int,
    latencyEnabled: Boolean,
    onTestLatency: () -> Unit,
    onCancelLatency: () -> Unit,
    modifier: Modifier = Modifier
) {
    BoxWithConstraints(modifier.fillMaxWidth()) {
        val stackActions = maxWidth < 300.dp || LocalDensity.current.fontScale >= 1.3f
        if (stackActions) {
            Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)) {
                Text(
                    text = title,
                    style = MaterialTheme.typography.titleLarge,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.fillMaxWidth().semantics { heading() }
                )
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(
                        IDrugSpacing.xs,
                        Alignment.End
                    )
                ) {
                    LocationHeaderActions(
                        refreshing = refreshing,
                        refreshEnabled = refreshEnabled,
                        onRefresh = onRefresh,
                        locationLayoutMode = locationLayoutMode,
                        onLocationLayoutMode = onLocationLayoutMode,
                        sweep = sweep,
                        configurationCount = configurationCount,
                        latencyEnabled = latencyEnabled,
                        onTestLatency = onTestLatency,
                        onCancelLatency = onCancelLatency
                    )
                }
            }
        } else {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
            ) {
                Text(
                    text = title,
                    style = MaterialTheme.typography.titleLarge,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f).semantics { heading() }
                )
                LocationHeaderActions(
                    refreshing = refreshing,
                    refreshEnabled = refreshEnabled,
                    onRefresh = onRefresh,
                    locationLayoutMode = locationLayoutMode,
                    onLocationLayoutMode = onLocationLayoutMode,
                    sweep = sweep,
                    configurationCount = configurationCount,
                    latencyEnabled = latencyEnabled,
                    onTestLatency = onTestLatency,
                    onCancelLatency = onCancelLatency
                )
            }
        }
    }
}

@Composable
private fun LocationHeaderActions(
    refreshing: Boolean,
    refreshEnabled: Boolean,
    onRefresh: () -> Unit,
    locationLayoutMode: LocationLayoutMode,
    onLocationLayoutMode: (LocationLayoutMode) -> Unit,
    sweep: LatencySweepUiState?,
    configurationCount: Int,
    latencyEnabled: Boolean,
    onTestLatency: () -> Unit,
    onCancelLatency: () -> Unit
) {
    LatencyTestButton(
        sweep = sweep,
        configurationCount = configurationCount,
        enabled = latencyEnabled,
        onStart = onTestLatency,
        onCancel = onCancelLatency
    )
    LocationLayoutSelector(
        locationLayoutMode = locationLayoutMode,
        onLocationLayoutMode = onLocationLayoutMode
    )
    FilledTonalIconButton(
        onClick = onRefresh,
        enabled = refreshEnabled && !refreshing
    ) {
        if (refreshing) {
            LoadingIndicator(modifier = Modifier.size(20.dp))
        } else {
            Icon(Icons.Rounded.Refresh, stringResource(R.string.home_sync))
        }
    }
}

@Composable
private fun LocationLayoutSelector(
    locationLayoutMode: LocationLayoutMode,
    onLocationLayoutMode: (LocationLayoutMode) -> Unit
) {
    val nextMode = if (locationLayoutMode == LocationLayoutMode.GRID) {
        LocationLayoutMode.LIST
    } else {
        LocationLayoutMode.GRID
    }
    FilledTonalIconButton(onClick = { onLocationLayoutMode(nextMode) }) {
        AnimatedContent(
            targetState = nextMode,
            transitionSpec = { fadeIn() togetherWith fadeOut() },
            label = "layout-selector-icon"
        ) { targetMode ->
            Icon(
                imageVector = if (targetMode == LocationLayoutMode.GRID) {
                    Icons.Rounded.GridView
                } else {
                    Icons.AutoMirrored.Rounded.ViewList
                },
                contentDescription = stringResource(
                    if (targetMode == LocationLayoutMode.GRID) {
                        R.string.location_layout_grid
                    } else {
                        R.string.location_layout_list
                    }
                )
            )
        }
    }
}

@Composable
private fun LatencyTestButton(
    sweep: LatencySweepUiState?,
    configurationCount: Int,
    enabled: Boolean,
    onStart: () -> Unit,
    onCancel: () -> Unit
) {
    val running = sweep?.running == true
    val actionLabel = stringResource(
        if (running) R.string.configuration_cancel_latency else R.string.configuration_test_latency
    )
    FilledTonalIconButton(
        onClick = if (running) onCancel else onStart,
        enabled = running || (enabled && configurationCount > 0),
        modifier = Modifier.semantics {
            liveRegion = LiveRegionMode.Polite
            if (running) stateDescription = "${sweep.completed}/${sweep.total}"
        }
    ) {
        Icon(
            imageVector = if (running) Icons.Rounded.Stop else Icons.Rounded.Speed,
            contentDescription = actionLabel
        )
    }
}

@Composable
@OptIn(ExperimentalFoundationApi::class)
private fun LocationCard(
    selectionEnabled: Boolean,
    location: ConnectionLocationUi,
    enabled: Boolean,
    onClick: () -> Unit,
    onVariant: (String) -> Unit,
    onDelete: (() -> Unit)?,
    onEdit: () -> Unit,
    layoutMode: LocationLayoutMode,
    latencyState: StateFlow<LatencyTestSnapshot>,
    onTest: (String) -> Unit,
    modifier: Modifier = Modifier
) {
    val latencyFlow = remember(latencyState, location) {
        latencyState.map { snapshot ->
            locationLatency(location, snapshot)
        }.distinctUntilChanged()
    }
    val latency by latencyFlow.collectAsStateWithLifecycle(
        initialValue = locationLatency(location, LatencyTestSnapshot())
    )
    var menuExpanded by remember { mutableStateOf(false) }
    var confirmDelete by remember { mutableStateOf(false) }
    val selectionDescription = when {
        location.deviceLimitBlocked -> stringResource(R.string.subscription_device_limit_blocked)
        location.accountBlockReason != null -> stringResource(R.string.saved_subscription_access_blocked)
        location.connected -> stringResource(R.string.connection_active)
        else -> null
    }
    val stateModifier = if (selectionDescription != null) {
        Modifier.semantics { stateDescription = selectionDescription }
    } else {
        Modifier
    }
    Surface(
        modifier = modifier
            .fillMaxWidth()
            .then(stateModifier)
            .combinedClickable(
                enabled = selectionEnabled && !location.blocked,
                onClick = onClick,
                onLongClick = onDelete?.takeIf { enabled }?.let { { confirmDelete = true } },
                role = Role.RadioButton
            )
            .semantics { selected = location.selected },
        shape = MaterialTheme.shapes.large,
        color = if (location.selected && !location.blocked) {
            MaterialTheme.colorScheme.primaryContainer
        } else {
            MaterialTheme.colorScheme.surfaceContainerLow
        },
        contentColor = if (location.blocked) {
            MaterialTheme.colorScheme.onSurface.copy(alpha = 0.38f)
        } else if (location.selected) {
            MaterialTheme.colorScheme.onPrimaryContainer
        } else {
            MaterialTheme.colorScheme.onSurface
        },
    ) {
        if (layoutMode == LocationLayoutMode.LIST) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 80.dp)
                    .padding(
                        start = IDrugSpacing.sm,
                        top = IDrugSpacing.xs,
                        end = IDrugSpacing.xxs,
                        bottom = IDrugSpacing.xs
                    ),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
            ) {
                LocationLeading(location)
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
                ) {
                    LocationTitle(location = location, compact = false)
                    LocationMetadata(
                        location = location,
                        result = latency.selected,
                        compact = false
                    )
                }
                LocationOptionsButton(
                    location = location,
                    enabled = enabled && !location.blocked,
                    expanded = menuExpanded,
                    onExpandedChange = { menuExpanded = it },
                    latency = latency,
                    onTest = onTest,
                    onEdit = onEdit,
                    onVariant = onVariant
                )
            }
        } else {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = 128.dp)
                    .padding(IDrugSpacing.sm),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    LocationLeading(location)
                    LocationOptionsButton(
                        location = location,
                        enabled = enabled && !location.blocked,
                        expanded = menuExpanded,
                        onExpandedChange = { menuExpanded = it },
                        latency = latency,
                        onTest = onTest,
                        onEdit = onEdit,
                        onVariant = onVariant
                    )
                }
                Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)) {
                    LocationTitle(location = location, compact = true)
                    LocationMetadata(
                        location = location,
                        result = latency.selected,
                        compact = true
                    )
                }
            }
        }
    }

    if (confirmDelete) {
        AlertDialog(
            onDismissRequest = { confirmDelete = false },
            title = {
                Text(stringResource(R.string.connection_delete_title, location.title))
            },
            text = { Text(stringResource(R.string.connection_delete_support)) },
            confirmButton = {
                TextButton(
                    onClick = {
                        confirmDelete = false
                        if (enabled) onDelete?.invoke()
                    }
                ) {
                    Text(
                        stringResource(R.string.connection_delete),
                        color = MaterialTheme.colorScheme.error
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmDelete = false }) {
                    Text(stringResource(R.string.cancel))
                }
            }
        )
    }
}

@Composable
private fun LocationLeading(location: ConnectionLocationUi) {
    Box(
        modifier = Modifier.size(IDrugSpacing.xl),
        contentAlignment = Alignment.Center
    ) {
        if (location.blocked) Icon(Icons.Rounded.Lock, contentDescription = null)
        else Text(
            location.emoji,
            style = MaterialTheme.typography.headlineSmall,
            modifier = Modifier.clearAndSetSemantics { }
        )
    }
}

@Composable
private fun LocationTitle(location: ConnectionLocationUi, compact: Boolean) {
    val numberMatch = remember(location.title) { LOCATION_NUMBER_SUFFIX.matchEntire(location.title) }
    val base = numberMatch?.groupValues?.get(1)?.trimEnd().orEmpty()
        .ifBlank { location.title }
    val suffix = numberMatch?.groupValues?.get(2)?.trim().orEmpty()
    val style = if (compact) MaterialTheme.typography.titleSmall else MaterialTheme.typography.titleMedium
    Row(modifier = Modifier.fillMaxWidth(), verticalAlignment = Alignment.Bottom) {
        Text(
            text = base,
            modifier = Modifier.weight(1f),
            style = style,
            minLines = 2,
            maxLines = 2,
            overflow = TextOverflow.Ellipsis
        )
        if (suffix.isNotBlank()) {
            Text(
                text = suffix,
                modifier = Modifier.padding(start = IDrugSpacing.xxs),
                style = style,
                maxLines = 1
            )
        }
    }
}

@Composable
private fun LocationMetadata(
    location: ConnectionLocationUi,
    result: LatencyResult?,
    compact: Boolean
) {
    if (location.deviceLimitBlocked) {
        Text(stringResource(R.string.subscription_device_limit_label),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant)
        return
    }
    if (location.accountBlockReason != null) {
        Text(
            stringResource(
                if (location.accountBlockReason == pw.idrug.connections.connection.AccountSubscriptionBlockReason.RENEW_REQUIRED)
                    R.string.saved_subscription_renew_label
                else R.string.saved_subscription_sign_in_label
            ),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant
        )
        return
    }
    val metadata = listOf(
        location.protocolLabel,
        location.selectedVariant.transportLabel
    ).filter(String::isNotBlank).joinToString(" · ")
    val metadataColor = if (location.selected) {
        MaterialTheme.colorScheme.onPrimaryContainer
    } else {
        MaterialTheme.colorScheme.onSurfaceVariant
    }
    if (compact) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
        ) {
            Text(
                text = metadata,
                modifier = Modifier.weight(1f),
                style = MaterialTheme.typography.bodySmall,
                color = metadataColor,
                minLines = 1,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            LatencyStatus(result = result)
        }
    } else {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
        ) {
            Text(
                text = metadata,
                modifier = Modifier.weight(1f),
                style = MaterialTheme.typography.bodySmall,
                color = metadataColor,
                minLines = 1,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            LatencyStatus(result = result)
        }
    }
}

@Composable
private fun LatencyStatus(result: LatencyResult?) {
    val testingDescription = stringResource(R.string.configuration_testing)
    when (result) {
        null -> Unit
        LatencyResult.Testing -> LoadingIndicator(
            modifier = Modifier
                .size(16.dp)
                .semantics { stateDescription = testingDescription }
        )
        is LatencyResult.Success -> Text(
            text = stringResource(R.string.configuration_latency_ms, result.ms),
            style = MaterialTheme.typography.labelSmall,
            color = MaterialTheme.colorScheme.primary,
            maxLines = 1
        )
        LatencyResult.Insecure -> Text(
            stringResource(R.string.configuration_insecure),
            style = MaterialTheme.typography.labelSmall,
            color = MaterialTheme.colorScheme.error,
            maxLines = 1
        )
        LatencyResult.Failed -> Text(
            stringResource(R.string.configuration_unreachable),
            style = MaterialTheme.typography.labelSmall,
            color = MaterialTheme.colorScheme.error,
            maxLines = 1
        )
    }
}

@Composable
private fun LocationOptionsButton(
    location: ConnectionLocationUi,
    enabled: Boolean,
    expanded: Boolean,
    onExpandedChange: (Boolean) -> Unit,
    latency: LocationLatencyUi,
    onTest: (String) -> Unit,
    onEdit: () -> Unit,
    onVariant: (String) -> Unit
) {
    Box {
        IconButton(
            onClick = { onExpandedChange(true) },
            enabled = enabled,
            modifier = Modifier.size(IDrugSize.touchTarget)
        ) {
            Icon(Icons.Rounded.MoreVert, stringResource(R.string.connection_options))
        }
        DropdownMenu(expanded = expanded, onDismissRequest = { onExpandedChange(false) }) {
            val selectedResult = latency.selected
            DropdownMenuItem(
                enabled = enabled && selectedResult != LatencyResult.Testing,
                text = { Text(stringResource(R.string.configuration_test)) },
                leadingIcon = {
                    if (selectedResult == LatencyResult.Testing) {
                        LoadingIndicator(Modifier.size(20.dp))
                    } else {
                        Icon(Icons.Rounded.Speed, contentDescription = null)
                    }
                },
                onClick = {
                    onExpandedChange(false)
                    onTest(location.selectedVariantId)
                }
            )
            DropdownMenuItem(
                enabled = enabled,
                text = { Text(stringResource(R.string.configuration_edit)) },
                leadingIcon = { Icon(Icons.Rounded.Edit, contentDescription = null) },
                onClick = {
                    onExpandedChange(false)
                    onEdit()
                }
            )
            if (location.variants.size > 1) {
                location.variants.forEach { variant ->
                    DropdownMenuItem(
                        enabled = enabled,
                        modifier = Modifier.semantics {
                            selected = variant.id == location.selectedVariantId
                        },
                        text = {
                            Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)) {
                                FlowRow(
                                    horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
                                    verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
                                ) {
                                    Text(
                                        variant.transportLabel,
                                        fontWeight = FontWeight.Medium,
                                        maxLines = 2,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                    LatencyStatus(
                                        result = latency.resultFor(variant.id)
                                    )
                                }
                                if (variant.securityLabel.isNotBlank()) {
                                    Text(
                                        variant.securityLabel,
                                        style = MaterialTheme.typography.bodySmall,
                                        color = MaterialTheme.colorScheme.onSurfaceVariant
                                    )
                                }
                            }
                        },
                        leadingIcon = {
                            if (variant.id == location.selectedVariantId) {
                                Icon(Icons.Rounded.Check, contentDescription = null)
                            }
                        },
                        onClick = {
                            onExpandedChange(false)
                            onVariant(variant.id)
                        }
                    )
                }
            }
        }
    }
}

private val LOCATION_NUMBER_SUFFIX = Regex("^(.*?)(\\s+(?:#|№)?\\d+)$")

@Composable
private fun EmptyConnections(modifier: Modifier = Modifier) {
    Surface(
        modifier = modifier
            .fillMaxWidth()
            .semantics { liveRegion = LiveRegionMode.Assertive },
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.surfaceContainerLow
    ) {
        Column(
            modifier = Modifier.padding(IDrugSpacing.lg),
            horizontalAlignment = Alignment.Start,
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
        ) {
            Icon(
                Icons.Rounded.Add,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.primary,
                modifier = Modifier.size(32.dp)
            )
            Text(
                stringResource(R.string.home_no_profiles),
                style = MaterialTheme.typography.titleLarge
            )
            Text(
                stringResource(R.string.home_no_profiles_support),
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
        }
    }
}

@Composable
private fun ConnectionError(message: String, onDismiss: () -> Unit) {
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.errorContainer,
        contentColor = MaterialTheme.colorScheme.onErrorContainer
    ) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(IDrugSpacing.md),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
        ) {
            Icon(Icons.Rounded.ErrorOutline, contentDescription = null)
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
            ) {
                Text(
                    stringResource(R.string.home_connection_error),
                    style = MaterialTheme.typography.titleMedium
                )
                Text(message, style = MaterialTheme.typography.bodyMedium)
            }
            IconButton(onClick = onDismiss) {
                Icon(Icons.Rounded.Close, stringResource(R.string.dismiss))
            }
        }
    }
}

@Composable
private fun ConnectionQuality(
    health: pw.idrug.connections.connection.ConnectionHealthSnapshot,
    connected: Boolean
) {
    var expanded by remember { mutableStateOf(false) }
    val warning = connected && health.status == pw.idrug.connections.connection.HealthState.DEGRADED
    Surface(
        modifier = Modifier.fillMaxWidth().padding(bottom = IDrugSpacing.md),
        color = if (warning) MaterialTheme.colorScheme.errorContainer else MaterialTheme.colorScheme.surfaceContainerLow,
        contentColor = if (warning) MaterialTheme.colorScheme.onErrorContainer else MaterialTheme.colorScheme.onSurface,
        shape = MaterialTheme.shapes.large
    ) {
        Column(Modifier.padding(IDrugSpacing.md), verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)) {
            Text(stringResource(R.string.health_quality_title), style = MaterialTheme.typography.titleSmall)
            Text(
                healthStatusText(health.status, health.issue),
                style = MaterialTheme.typography.bodyMedium
            )
            if (connected && health.status == pw.idrug.connections.connection.HealthState.HEALTHY) {
                Text(
                    stringResource(if (health.evidence == pw.idrug.connections.connection.HealthEvidence.VPN_PATH)
                        R.string.health_scope_vpn_path else R.string.health_scope_core_only),
                    style = MaterialTheme.typography.bodySmall
                )
            }
            Row(horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)) {
                if (connected) TextButton(onClick = { pw.idrug.connections.Application.requestConnectionHealthCheck() }) {
                    Text(stringResource(R.string.health_check_now))
                }
                if (health.history.isNotEmpty()) TextButton(onClick = { expanded = !expanded }) {
                    Text(stringResource(if (expanded) R.string.health_history_hide else R.string.health_history_show))
                }
            }
            AnimatedVisibility(visible = expanded) {
                Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)) {
                    health.history.asReversed().forEach { event ->
                        Text(
                            DateFormat.getTimeInstance(DateFormat.SHORT).format(Date(event.atMillis)) + " · " +
                                healthStatusText(event.status, event.issue),
                            style = MaterialTheme.typography.bodySmall
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun healthStatusText(
    status: pw.idrug.connections.connection.HealthState,
    issue: pw.idrug.connections.connection.HealthIssue
): String = stringResource(when {
    issue == pw.idrug.connections.connection.HealthIssue.NO_NETWORK -> R.string.connection_waiting_network
    status == pw.idrug.connections.connection.HealthState.DEGRADED -> R.string.health_quality_degraded
    status == pw.idrug.connections.connection.HealthState.CHECKING -> R.string.health_quality_checking
    status == pw.idrug.connections.connection.HealthState.HEALTHY -> R.string.health_quality_responding
    else -> R.string.health_quality_unknown
})
