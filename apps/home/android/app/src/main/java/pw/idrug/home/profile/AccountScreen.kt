@file:OptIn(
    androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class,
    androidx.compose.material3.ExperimentalMaterial3Api::class
)

package pw.idrug.home

import androidx.compose.foundation.Image
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.Logout
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.rounded.AccountCircle
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.rounded.Computer
import androidx.compose.material.icons.rounded.DeleteOutline
import androidx.compose.material.icons.rounded.Devices
import androidx.compose.material.icons.rounded.Router
import androidx.compose.material.icons.rounded.GroupAdd
import androidx.compose.material.icons.rounded.SupportAgent
import androidx.compose.material.icons.rounded.Payment
import androidx.compose.material.icons.rounded.PhoneAndroid
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material.icons.rounded.Shield
import androidx.compose.material.icons.rounded.Sync
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.SmallFloatingActionButton
import androidx.compose.material3.animateFloatingActionButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.ButtonGroupDefaults
import androidx.compose.material3.LinearWavyProgressIndicator
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.SegmentedListItem
import androidx.compose.material3.ToggleButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.draw.clip
import androidx.compose.ui.Modifier
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.Dp
import kotlinx.coroutines.CancellationException
import coil3.compose.AsyncImage
import java.net.URI
import java.time.Instant
import java.time.OffsetDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale

internal fun resolveAccountAvatarSizeDp(
    availableContentWidthDp: Int,
    fontScale: Float
): Int = if (availableContentWidthDp <= 328 || fontScale >= 1.3f) 72 else 96

internal fun shouldStackPaymentOptions(
    availableWidthDp: Int,
    fontScale: Float,
    optionCount: Int
): Boolean = optionCount <= 1 || optionCount > 4 || fontScale >= 1.3f ||
    availableWidthDp < optionCount * 88

@Composable
internal fun AccountTopAppBarTitle(
    expanded: Boolean,
    account: AccountUiState,
    authWorking: Boolean,
    onLogout: () -> Unit
) {
    val snapshot = account.snapshot
    val displayName = snapshot?.displayName ?: account.cachedDisplayName
        ?: stringResource(R.string.home_idrug_user)

    if (!expanded) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
        ) {
            AccountAvatar(snapshot = snapshot, size = IDrugSpacing.xl)
            Text(
                text = displayName,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
        }
        return
    }

    BoxWithConstraints(Modifier.fillMaxWidth()) {
        val fontScale = LocalDensity.current.fontScale
        val avatarSize = resolveAccountAvatarSizeDp(
            availableContentWidthDp = maxWidth.value.toInt(),
            fontScale = fontScale
        ).dp
        val stackLogout = maxWidth < 260.dp || fontScale >= 1.5f
        val email = snapshot?.email.takeUnless { fontScale >= 1.3f }

        if (stackLogout) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(bottom = IDrugSpacing.md),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
            ) {
                AccountTopBarIdentity(
                    snapshot = snapshot,
                    displayName = displayName,
                    email = email,
                    loading = account.loading,
                    avatarSize = avatarSize,
                    modifier = Modifier.fillMaxWidth()
                )
                AccountLogoutButton(
                    authWorking = authWorking,
                    onLogout = onLogout,
                    modifier = Modifier.align(Alignment.End)
                )
            }
        } else {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(bottom = IDrugSpacing.md),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
            ) {
                AccountTopBarIdentity(
                    snapshot = snapshot,
                    displayName = displayName,
                    email = email,
                    loading = account.loading,
                    avatarSize = avatarSize,
                    modifier = Modifier.weight(1f)
                )
                AccountLogoutButton(
                    authWorking = authWorking,
                    onLogout = onLogout
                )
            }
        }
    }
}

@Composable
private fun AccountTopBarIdentity(
    snapshot: AccountSnapshot?,
    displayName: String,
    email: String?,
    loading: Boolean,
    avatarSize: Dp,
    modifier: Modifier = Modifier
) {
    Row(
        modifier = modifier,
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
    ) {
        AccountAvatar(snapshot = snapshot, size = avatarSize)
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
            ) {
                Text(
                    text = displayName,
                    modifier = Modifier.weight(1f, fill = false),
                    maxLines = if (email == null) 1 else 2,
                    overflow = TextOverflow.Ellipsis
                )
                if (loading) {
                    LoadingIndicator(modifier = Modifier.size(IDrugSpacing.md))
                }
            }
            email?.let {
                Text(
                    text = it,
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
        }
    }
}

@Composable
private fun AccountLogoutButton(
    authWorking: Boolean,
    onLogout: () -> Unit,
    modifier: Modifier = Modifier
) {
    FilledTonalIconButton(
        onClick = onLogout,
        enabled = !authWorking,
        modifier = modifier.size(IDrugSize.touchTarget)
    ) {
        Icon(
            imageVector = Icons.AutoMirrored.Rounded.Logout,
            contentDescription = stringResource(R.string.account_logout)
        )
    }
}

@Composable
private fun AccountAvatar(
    snapshot: AccountSnapshot?,
    size: Dp
) {
    val avatarShape = MaterialShapes.Cookie9Sided.toShape()
    val avatar = remember(snapshot?.avatarUrl) { safeHttps(snapshot?.avatarUrl) }

    Surface(
        modifier = Modifier.size(size),
        shape = avatarShape,
        color = MaterialTheme.colorScheme.primaryContainer
    ) {
        Surface(
            modifier = Modifier
                .fillMaxSize()
                .padding(IDrugSpacing.xxs),
            shape = avatarShape,
            color = MaterialTheme.colorScheme.secondaryContainer,
            contentColor = MaterialTheme.colorScheme.onSecondaryContainer
        ) {
            Box(contentAlignment = Alignment.Center) {
                Icon(
                    imageVector = Icons.Rounded.AccountCircle,
                    contentDescription = null,
                    modifier = Modifier.size(
                        if (size <= IDrugSpacing.xl) 20.dp else IDrugSpacing.xxl
                    )
                )
                if (avatar != null) {
                    AsyncImage(
                        model = avatar,
                        contentDescription = null,
                        modifier = Modifier.fillMaxSize(),
                        contentScale = ContentScale.Crop
                    )
                }
            }
        }
    }
}

internal class ProfileTools {
    var inBar by mutableStateOf(false)
    var support by mutableStateOf(false)
    var referrals by mutableStateOf(false)
}

@Composable
internal fun AccountScreen(
    account: AccountUiState,
    authWorking: Boolean,
    onLogin: () -> Unit,
    onRefresh: () -> Unit,
    onRefreshDevices: () -> Unit,
    onDeleteDevice: (String) -> Unit,
    onCreatePayment: (Int, String) -> Unit,
    onClaimFreeTrial: () -> Unit,
    onValidatePromo: suspend (Int, String) -> PromoQuote,
    onTelegram: () -> Unit,
    bottomContentPadding: Dp,
    tools: ProfileTools = remember { ProfileTools() },
    router: @Composable (Boolean) -> Unit = {}
) {
    var supportSheetOpen by remember { mutableStateOf(false) }
    if (supportSheetOpen) SupportSheet(onDismiss = { supportSheetOpen = false })
    Box(
        modifier = Modifier.fillMaxSize(),
        contentAlignment = Alignment.TopCenter
    ) {
        if (account.loggedIn) {
            LoggedInAccount(
                account = account,
                authWorking = authWorking,
                onLogin = onLogin,
                onRefresh = onRefresh,
                onRefreshDevices = onRefreshDevices,
                onDeleteDevice = onDeleteDevice,
                onCreatePayment = onCreatePayment,
                onClaimFreeTrial = onClaimFreeTrial,
                onValidatePromo = onValidatePromo,
                onTelegram = onTelegram,
                bottomContentPadding = bottomContentPadding,
                tools = tools,
                router = router
            )
        } else {
            LoggedOutAccount(
                authWorking = authWorking,
                onLogin = onLogin,
                onSupport = { supportSheetOpen = true },
                bottomContentPadding = bottomContentPadding
            )
        }
    }
}

@Composable
private fun LoggedOutAccount(
    authWorking: Boolean,
    onLogin: () -> Unit,
    onSupport: () -> Unit,
    bottomContentPadding: Dp
) {
    BoxWithConstraints(Modifier.widthIn(max = 560.dp).fillMaxSize()) {
        val side = if (maxWidth >= 480.dp) IDrugSpacing.lg else IDrugSpacing.md
        LazyColumn(
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(
                start = side,
                top = IDrugSpacing.sm,
                end = side,
                bottom = IDrugSpacing.lg + bottomContentPadding
            ),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.lg)
        ) {
            item(key = "sign-in") {
                AccountSignInCard(authWorking, onLogin)
            }
            item(key = "account-benefits") {
                SettingsSection(stringResource(R.string.profile_guest_benefits)) {
                    val colors = MaterialTheme.colorScheme
                    val itemColors = ListItemDefaults.segmentedColors(
                        containerColor = colors.surfaceContainerLow,
                        leadingContentColor = colors.primary,
                        supportingContentColor = colors.onSurfaceVariant
                    )
                    SegmentedListItem(
                        shapes = ListItemDefaults.segmentedShapes(0, 2),
                        colors = itemColors,
                        leadingContent = { Icon(Icons.Rounded.Shield, null) },
                        supportingContent = { Text(stringResource(R.string.profile_guest_subscription_hint)) }
                    ) {
                        Text(stringResource(R.string.profile_guest_subscription), style = MaterialTheme.typography.titleMedium)
                    }
                    GroupDivider()
                    SegmentedListItem(
                        shapes = ListItemDefaults.segmentedShapes(1, 2),
                        colors = itemColors,
                        leadingContent = { Icon(Icons.Rounded.Devices, null) },
                        supportingContent = { Text(stringResource(R.string.profile_guest_devices_hint)) }
                    ) {
                        Text(stringResource(R.string.account_devices_title), style = MaterialTheme.typography.titleMedium)
                    }
                }
            }
            item(key = "support") {
                SegmentedListItem(
                    onClick = onSupport,
                    modifier = Modifier.fillMaxWidth().semantics { role = Role.Button },
                    shapes = ListItemDefaults.segmentedShapes(0, 1),
                    colors = ListItemDefaults.segmentedColors(
                        containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
                        leadingContentColor = MaterialTheme.colorScheme.primary,
                        supportingContentColor = MaterialTheme.colorScheme.onSurfaceVariant
                    ),
                    leadingContent = { Icon(Icons.Rounded.SupportAgent, null) },
                    supportingContent = { Text(stringResource(R.string.support_intro)) },
                    trailingContent = { Icon(Icons.AutoMirrored.Rounded.KeyboardArrowRight, null) }
                ) {
                    Text(stringResource(R.string.support_title), style = MaterialTheme.typography.titleMediumEmphasized)
                }
            }
        }
    }
}

@Composable
private fun AccountSignInCard(authWorking: Boolean, onLogin: () -> Unit) {
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.extraLarge,
        color = MaterialTheme.colorScheme.primaryContainer,
        contentColor = MaterialTheme.colorScheme.onPrimaryContainer
    ) {
        Column(
            modifier = Modifier.padding(IDrugSpacing.lg),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
        ) {
            Box(Modifier.size(88.dp).clip(MaterialShapes.Cookie9Sided.toShape())) {
                Image(painterResource(R.mipmap.ic_launcher_background), null, Modifier.fillMaxSize())
                Image(painterResource(R.mipmap.ic_launcher_foreground), null, Modifier.fillMaxSize())
            }
            Text(
                text = stringResource(R.string.account_native_title),
                modifier = Modifier.semantics { heading() },
                style = MaterialTheme.typography.headlineSmallEmphasized,
                textAlign = TextAlign.Center
            )
            Text(
                text = stringResource(R.string.profile_guest_sign_in_hint),
                style = MaterialTheme.typography.bodyLarge,
                textAlign = TextAlign.Center
            )
            val height = ButtonDefaults.MediumContainerHeight
            Button(
                onClick = onLogin,
                shapes = ButtonDefaults.shapesFor(height),
                enabled = !authWorking,
                contentPadding = ButtonDefaults.contentPaddingFor(height),
                modifier = Modifier.fillMaxWidth().heightIn(min = height)
                    .semantics { liveRegion = LiveRegionMode.Polite }
            ) {
                if (authWorking) {
                    LoadingIndicator(Modifier.size(IDrugSpacing.lg))
                } else {
                    Surface(shape = CircleShape, color = MaterialTheme.colorScheme.surfaceBright) {
                        Image(
                            painter = painterResource(R.drawable.home),
                            contentDescription = null,
                            modifier = Modifier.padding(IDrugSpacing.xxs).size(IDrugSpacing.md)
                        )
                    }
                }
                Spacer(Modifier.width(IDrugSpacing.xs))
                Text(
                    text = stringResource(
                        if (authWorking) R.string.account_signing_in
                        else R.string.account_sign_in
                    ),
                    style = MaterialTheme.typography.titleMediumEmphasized,
                    textAlign = TextAlign.Center
                )
            }
        }
    }
}

@Composable
private fun LoggedInAccount(
    account: AccountUiState,
    authWorking: Boolean,
    onLogin: () -> Unit,
    onRefresh: () -> Unit,
    onRefreshDevices: () -> Unit,
    onDeleteDevice: (String) -> Unit,
    onCreatePayment: (Int, String) -> Unit,
    onClaimFreeTrial: () -> Unit,
    onValidatePromo: suspend (Int, String) -> PromoQuote,
    onTelegram: () -> Unit,
    bottomContentPadding: Dp,
    tools: ProfileTools,
    router: @Composable (Boolean) -> Unit
) {
    val snapshot = account.snapshot
    val horizontalContentPadding = if (androidx.compose.ui.platform.LocalWindowInfo.current.containerDpSize.width >= 600.dp) {
        IDrugSpacing.lg
    } else {
        IDrugSpacing.md
    }
    var pendingRemoval by remember { mutableStateOf<AccountDevice?>(null) }
    var devicesSheetOpen by rememberSaveable { mutableStateOf(false) }
    val accountListState = rememberLazyListState()
    val density = LocalDensity.current
    val fabHideThresholdPx = with(density) { IDrugSize.touchTarget.roundToPx() }
    var fabVisible by remember { mutableStateOf(true) }

    LaunchedEffect(accountListState, fabHideThresholdPx) {
        var previousIndex = accountListState.firstVisibleItemIndex
        var previousOffset = accountListState.firstVisibleItemScrollOffset
        var accumulatedDownPx = 0
        snapshotFlow {
            Triple(
                accountListState.firstVisibleItemIndex,
                accountListState.firstVisibleItemScrollOffset,
                accountListState.isScrollInProgress,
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
                hideThresholdPx = fabHideThresholdPx,
            )
            fabVisible = decision.visible
            accumulatedDownPx = decision.accumulatedDownPx
            previousIndex = index
            previousOffset = offset
        }
    }

    // Keep the floating shortcuts only where the payment intro has room for them.
    // On compact screens and over interactive rows the same actions live in the app bar.
    LaunchedEffect(accountListState, density) {
        val safeBand = with(density) { 128.dp.roundToPx()..150.dp.roundToPx() }
        snapshotFlow {
            val info = accountListState.layoutInfo
            val payment = info.visibleItemsInfo.firstOrNull { it.key == "payment" }
            accountListState.canScrollBackward || payment == null || info.viewportEndOffset - payment.offset !in safeBand
        }.collect { tools.inBar = it }
    }
    if (tools.support) SupportSheet(onDismiss = { tools.support = false })
    if (tools.referrals) ReferralsSheet(onDismiss = { tools.referrals = false })
    LaunchedEffect(account.devices.snapshot, pendingRemoval?.id) {
        val pendingId = pendingRemoval?.id ?: return@LaunchedEffect
        val currentDevice = account.devices.snapshot?.devices
            ?.firstOrNull { it.id == pendingId }
        if (currentDevice?.state?.canUnlink() != true || currentDevice.canDelete != true) {
            pendingRemoval = null
        }
    }

    pendingRemoval?.let { device ->
        AlertDialog(
            onDismissRequest = { pendingRemoval = null },
            icon = {
                Icon(
                    imageVector = Icons.Rounded.Devices,
                    contentDescription = null
                )
            },
            title = {
                Text(stringResource(R.string.account_device_unlink_title, device.name))
            },
            text = {
                Text(if (device.thisRouter) "Роутер будет отвязан. Когда ключ перестанет действовать, весь дом может остаться без VPN." else stringResource(R.string.account_device_unlink_support))
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        pendingRemoval = null
                        onDeleteDevice(device.id)
                    },
                    modifier = Modifier.heightIn(min = IDrugSize.touchTarget),
                    colors = ButtonDefaults.textButtonColors(
                        contentColor = MaterialTheme.colorScheme.error
                    )
                ) {
                    Text(stringResource(R.string.account_device_unlink_confirm))
                }
            },
            dismissButton = {
                TextButton(
                    onClick = { pendingRemoval = null },
                    modifier = Modifier.heightIn(min = IDrugSize.touchTarget)
                ) {
                    Text(stringResource(R.string.cancel))
                }
            }
        )
    }

    if (devicesSheetOpen) {
        ProfileSheetScaffold(
            title = stringResource(R.string.account_devices_title),

            icon = Icons.Rounded.Devices,
            onDismiss = { devicesSheetOpen = false },
            stableHeight = true,
            actions = {
                IconButton(
                    onClick = onRefreshDevices,
                    enabled = !account.devices.loading && account.devices.deletingDeviceIds.isEmpty()
                ) {
                    if (account.devices.loading) LoadingIndicator(Modifier.size(IDrugSpacing.lg))
                    else Icon(Icons.Rounded.Refresh, stringResource(R.string.account_devices_refresh))
                }
            }
        ) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState())
                    .padding(
                        start = IDrugSpacing.md,
                        end = IDrugSpacing.md,
                        bottom = IDrugSpacing.lg
                    )
            ) {
                AccountDevicesSection(
                    state = account.devices,
                    onRefresh = onRefreshDevices,
                    onUnlink = { pendingRemoval = it },
                    router = { router(true) }
                )
            }
        }
    }

    Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
        LazyColumn(
            state = accountListState,
            modifier = Modifier
                .widthIn(max = IDrugSize.contentMaxWidth)
                .fillMaxWidth()
                .fillMaxHeight(),
            contentPadding = PaddingValues(
                start = horizontalContentPadding,
                top = IDrugSpacing.sm,
                end = horizontalContentPadding,
                bottom = IDrugSpacing.sm + bottomContentPadding + 132.dp
            ),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.md)
        ) {
            if (!account.error.isNullOrBlank()) {
                item(key = "account-error") {
                    AccountError(
                        message = account.error,
                        onRefresh = onRefresh
                    )
                }
            }

            when {
                snapshot != null -> {
                    item(key = "subscription-summary") {
                        Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
                            SubscriptionSummary(snapshot, !account.working, onClaimFreeTrial)
                            AccountDevicesLauncher(
                                state = account.devices,
                                warning = account.devices.snapshot?.overLimit == true,
                                onClick = { devicesSheetOpen = true }
                            )
                        }
                    }
                    if (account.devices.snapshot?.devices?.none { it.thisRouter } == true && !account.devices.loading) {
                        item(key = "router") { router(false) }
                    }
                    item(key = "linked-accounts") {
                        LinkedAccountsSection(
                            snapshot = snapshot,
                            authWorking = authWorking,
                            onGoogle = onLogin,
                            telegramAvailable = account.playPaymentAvailable,
                            telegramWorking = account.working,
                            onTelegram = onTelegram
                        )
                    }
                    if (account.paymentVisible) {
                        item(key = "payment") {
                            PaymentSection(
                                options = snapshot.paymentOptions,
                                working = account.working,
                                onValidatePromo = onValidatePromo,
                                onPay = onCreatePayment
                            )
                        }
                    }
                }

                account.loading -> {
                    item(key = "account-loading") {
                        Box(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(vertical = IDrugSpacing.xxl),
                            contentAlignment = Alignment.Center
                        ) {
                            LoadingIndicator()
                        }
                    }
                }
            }
        }

        if (!tools.inBar) Column(
            modifier = Modifier
                .align(Alignment.BottomEnd)
                .padding(
                    end = horizontalContentPadding,
                    bottom = bottomContentPadding + IDrugSpacing.md,
                )
                .animateFloatingActionButton(
                    visible = fabVisible,
                    alignment = Alignment.BottomEnd,
                ),
            horizontalAlignment = Alignment.End,
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
        ) {
            SmallFloatingActionButton(
                onClick = { tools.referrals = true },
                containerColor = MaterialTheme.colorScheme.secondaryContainer,
                contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
            ) {
                Icon(
                    Icons.Rounded.GroupAdd,
                    contentDescription = stringResource(R.string.referrals_title),
                )
            }
            FloatingActionButton(
                onClick = { tools.support = true },
                containerColor = MaterialTheme.colorScheme.primaryContainer,
                contentColor = MaterialTheme.colorScheme.onPrimaryContainer,
            ) {
                Icon(
                    Icons.Rounded.SupportAgent,
                    contentDescription = stringResource(R.string.support_title),
                )
            }
        }
    }
}

@Composable
private fun AccountError(
    message: String,
    onRefresh: () -> Unit
) {
    Surface(
        modifier = Modifier
            .fillMaxWidth()
            .semantics { liveRegion = LiveRegionMode.Assertive },
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.errorContainer,
        contentColor = MaterialTheme.colorScheme.onErrorContainer
    ) {
        Column(
            modifier = Modifier.padding(IDrugSpacing.md),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
            horizontalAlignment = Alignment.End
        ) {
            Text(
                text = message,
                modifier = Modifier.fillMaxWidth(),
                style = MaterialTheme.typography.bodyMedium
            )
            TextButton(
                onClick = onRefresh,
                colors = ButtonDefaults.textButtonColors(
                    contentColor = MaterialTheme.colorScheme.onErrorContainer
                )
            ) {
                Text(stringResource(R.string.account_refresh))
            }
        }
    }
}

@Composable
private fun SubscriptionSummary(
    snapshot: AccountSnapshot,
    trialEnabled: Boolean,
    onClaimFreeTrial: () -> Unit
) {
    val active = snapshot.subscriptionActive
    val days = snapshot.daysLeft.coerceAtLeast(0)
    val colors = MaterialTheme.colorScheme
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = ListItemDefaults.segmentedShapes(0, 2).shape,
        color = if (active) colors.primaryContainer else colors.secondaryContainer,
        contentColor = if (active) colors.onPrimaryContainer else colors.onSecondaryContainer
    ) {
        Column(
            modifier = Modifier.padding(IDrugSpacing.lg),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
            ) {
                Icon(if (active) Icons.Rounded.CheckCircle else Icons.Rounded.Shield, null)
                Text(
                    text = stringResource(
                        if (active) R.string.account_subscription_active
                        else R.string.account_subscription_inactive
                    ),
                    modifier = Modifier.semantics { heading() },
                    style = MaterialTheme.typography.titleMediumEmphasized
                )
            }
            if (active) {
                BoxWithConstraints(Modifier.fillMaxWidth().semantics(mergeDescendants = true) {}) {
                    val narrow = maxWidth / LocalDensity.current.fontScale < 280.dp
                    val numberStyle = if (days > 999 || narrow) MaterialTheme.typography.headlineMediumEmphasized
                        else MaterialTheme.typography.displaySmallEmphasized
                    val label = pluralStringResource(R.plurals.account_days_remaining, days)
                    if (narrow) {
                        Column {
                            Text(days.toString(), style = numberStyle)
                            Text(label, style = MaterialTheme.typography.titleMedium)
                        }
                    } else {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
                        ) {
                            Text(days.toString(), style = numberStyle)
                            Text(label, style = MaterialTheme.typography.titleMedium)
                        }
                    }
                }
            } else {
                Text(
                    text = stringResource(
                        if (snapshot.freeTrialAvailable) R.string.account_free_trial_hint
                        else R.string.account_subscription_inactive_support
                    ),
                    style = MaterialTheme.typography.bodyLarge
                )
            }
            if (snapshot.freeTrialAvailable) {
                Button(
                    onClick = onClaimFreeTrial,
                    enabled = trialEnabled,
                    modifier = Modifier.fillMaxWidth().heightIn(min = ButtonDefaults.MediumContainerHeight),
                    shapes = ButtonDefaults.shapesFor(ButtonDefaults.MediumContainerHeight)
                ) {
                    Text(stringResource(R.string.account_free_trial_button), textAlign = TextAlign.Center)
                }
            }
        }
    }
}

@Composable
private fun AccountDevicesLauncher(
    state: AccountDevicesUiState,
    warning: Boolean,
    onClick: () -> Unit
) {
    val snapshot = state.snapshot
    val openDescription = stringResource(R.string.account_devices_open)
    val colors = MaterialTheme.colorScheme
    SegmentedListItem(
        onClick = onClick,
        modifier = Modifier.fillMaxWidth().semantics {
            role = Role.Button
            contentDescription = openDescription
        },
        shapes = ListItemDefaults.segmentedShapes(1, 2),
        colors = ListItemDefaults.segmentedColors(
            containerColor = if (warning) colors.errorContainer else colors.surfaceContainerLow
        ),
        leadingContent = {
            Icon(Icons.Rounded.Devices, null, tint = if (warning) colors.onErrorContainer else colors.primary)
        },
        trailingContent = {
            Icon(Icons.AutoMirrored.Rounded.KeyboardArrowRight, null,
                tint = if (warning) colors.onErrorContainer else colors.onSurfaceVariant)
        },
        supportingContent = {
            Text(
                text = when {
                    warning -> stringResource(R.string.account_devices_open_warning)
                    snapshot != null -> stringResource(R.string.account_devices_usage, snapshot.used, snapshot.limit)
                    state.loading -> stringResource(R.string.account_devices_loading)
                    else -> stringResource(R.string.account_devices_open_support)
                },
                color = if (warning) colors.onErrorContainer else colors.onSurfaceVariant
            )
        }
    ) {
        Text(
            text = stringResource(R.string.account_devices_title),
            style = MaterialTheme.typography.titleMediumEmphasized,
            color = if (warning) colors.onErrorContainer else colors.onSurface
        )
    }
}

@Composable
private fun AccountDevicesSection(
    state: AccountDevicesUiState,
    onRefresh: () -> Unit,
    onUnlink: (AccountDevice) -> Unit,
    router: @Composable () -> Unit
) {
    val snapshot = state.snapshot
    val locale = LocalConfiguration.current.locales[0]

    Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)) {
        when {
            snapshot == null && state.loading -> {
                Surface(
                    modifier = Modifier.fillMaxWidth(),
                    shape = MaterialTheme.shapes.extraLarge,
                    color = MaterialTheme.colorScheme.surfaceContainerLow
                ) {
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(IDrugSpacing.xl),
                        contentAlignment = Alignment.Center
                    ) {
                        LoadingIndicator()
                    }
                }
            }

            snapshot == null -> {
                Surface(
                    modifier = Modifier.fillMaxWidth(),
                    shape = MaterialTheme.shapes.extraLarge,
                    color = MaterialTheme.colorScheme.surfaceContainerLow
                ) {
                    Column(
                        modifier = Modifier.padding(IDrugSpacing.md),
                        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
                    ) {
                        Text(
                            text = stringResource(R.string.account_devices_unavailable),
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                        TextButton(
                            onClick = onRefresh,
                            modifier = Modifier
                                .align(Alignment.End)
                                .heightIn(min = IDrugSize.touchTarget)
                        ) {
                            Text(stringResource(R.string.account_devices_refresh))
                        }
                    }
                }
            }

            else -> {
                DeviceUsageSummary(snapshot)
                if (snapshot.devices.isEmpty()) {
                    Surface(
                        modifier = Modifier.fillMaxWidth(),
                        shape = MaterialTheme.shapes.extraLarge,
                        color = MaterialTheme.colorScheme.surfaceContainerLow
                    ) {
                        Column(
                            modifier = Modifier.padding(IDrugSpacing.lg),
                            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
                        ) {
                            Text(
                                text = stringResource(R.string.account_devices_empty),
                                style = MaterialTheme.typography.titleMedium
                            )
                            Text(
                                text = stringResource(R.string.account_devices_empty_support),
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }
                } else {
                    Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
                        snapshot.devices.forEachIndexed { index, device ->
                            AccountDeviceCard(
                                index = index,
                                count = snapshot.devices.size,
                                device = device,
                                deleting = device.id in state.deletingDeviceIds,
                                locale = locale,
                                onUnlink = { onUnlink(device) },
                                router = router
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun DeviceUsageSummary(snapshot: AccountDevicesSnapshot) {
    val containerColor = if (snapshot.overLimit) {
        MaterialTheme.colorScheme.errorContainer
    } else {
        MaterialTheme.colorScheme.secondaryContainer
    }
    val contentColor = if (snapshot.overLimit) {
        MaterialTheme.colorScheme.onErrorContainer
    } else {
        MaterialTheme.colorScheme.onSecondaryContainer
    }
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.extraLarge,
        color = containerColor,
        contentColor = contentColor
    ) {
        Row(
            modifier = Modifier.padding(IDrugSpacing.md),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
        ) {
            Icon(
                imageVector = Icons.Rounded.Devices,
                contentDescription = null,
                modifier = Modifier.size(IDrugSpacing.lg)
            )
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
            ) {
                Text(
                    text = stringResource(
                        R.string.account_devices_usage,
                        snapshot.used,
                        snapshot.limit
                    ),
                    style = MaterialTheme.typography.titleMediumEmphasized
                )
                if (snapshot.limit > 0) {
                    LinearWavyProgressIndicator(
                        progress = { (snapshot.used.toFloat() / snapshot.limit).coerceIn(0f, 1f) },
                        modifier = Modifier.fillMaxWidth().padding(vertical = IDrugSpacing.xs),
                        color = contentColor,
                        trackColor = contentColor.copy(alpha = 0.16f)
                    )
                }
                Text(
                    text = if (snapshot.overLimit) {
                        stringResource(R.string.account_devices_over_limit)
                    } else {
                        pluralStringResource(
                            R.plurals.account_devices_available,
                            snapshot.available,
                            snapshot.available
                        )
                    },
                    style = MaterialTheme.typography.bodyMedium
                )
            }
        }
    }
}

@Composable
private fun AccountDeviceCard(
    index: Int,
    count: Int,
    device: AccountDevice,
    deleting: Boolean,
    locale: Locale,
    onUnlink: () -> Unit,
    router: @Composable () -> Unit
) {
    val statusLabel = stringResource(device.state.labelResource())
    val unlinkDescription = stringResource(R.string.account_device_unlink_description, device.name)
    val lastUsed = remember(device.lastUsedAt, locale) {
        formatAccountDeviceTimestamp(device.lastUsedAt, locale)
    }
    val unknownPlatform = stringResource(R.string.account_device_unknown_platform)
    val platform = remember(device.os, device.osVersion, unknownPlatform) {
        listOfNotNull(device.os ?: unknownPlatform, device.osVersion).joinToString(" ")
    }
    val distinctModel = remember(device.name, device.model) {
        device.model?.takeUnless { it.equals(device.name, ignoreCase = true) }
    }
    val platformIcon = remember(device.os) {
        when {
            device.os == "OpenWrt" -> Icons.Rounded.Router
        device.os == null -> Icons.Rounded.Devices
            device.os.contains("windows", ignoreCase = true) ||
                device.os.contains("linux", ignoreCase = true) ||
                device.os.contains("mac", ignoreCase = true) -> Icons.Rounded.Computer
            else -> Icons.Rounded.PhoneAndroid
        }
    }

    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = ListItemDefaults.segmentedShapes(index, count).shape,
        color = MaterialTheme.colorScheme.surfaceContainerLow
    ) {
        Column(
            modifier = Modifier.padding(IDrugSpacing.md),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
            ) {
                Surface(
                    shape = CircleShape,
                    color = MaterialTheme.colorScheme.surfaceContainerHighest,
                    contentColor = MaterialTheme.colorScheme.onSurfaceVariant
                ) {
                    Icon(
                        imageVector = platformIcon,
                        contentDescription = null,
                        modifier = Modifier
                            .padding(IDrugSpacing.sm)
                            .size(IDrugSpacing.lg)
                    )
                }
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
                ) {
                    Text(
                        text = device.name,
                        style = MaterialTheme.typography.titleMediumEmphasized,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis
                    )
                    distinctModel?.let { model ->
                        Text(
                            text = model,
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis
                        )
                    }
                    Text(
                        text = platform,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis
                    )
                    lastUsed?.let {
                        Text(
                            text = stringResource(R.string.account_device_last_used, it),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }
            }

            if (device.thisRouter) router()
            GroupDivider()
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
            ) {
                Icon(
                    imageVector = if (device.state == AccountDeviceState.ACTIVE) {
                        Icons.Rounded.CheckCircle
                    } else {
                        Icons.Rounded.Sync
                    },
                    contentDescription = null,
                    tint = if (device.state == AccountDeviceState.ACTIVE) {
                        MaterialTheme.colorScheme.primary
                    } else {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    },
                    modifier = Modifier.size(IDrugSpacing.md)
                )
                Text(
                    text = statusLabel,
                    modifier = Modifier.weight(1f),
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
                if (device.canDelete) TextButton(
                    onClick = onUnlink,
                    enabled = device.state.canUnlink() && !deleting,
                    modifier = Modifier
                        .heightIn(min = IDrugSize.touchTarget)
                        .semantics { contentDescription = unlinkDescription },
                    colors = ButtonDefaults.textButtonColors(
                        contentColor = MaterialTheme.colorScheme.error
                    )
                ) {
                    if (deleting) {
                        LoadingIndicator(modifier = Modifier.size(IDrugSpacing.md))
                    } else {
                        Icon(
                            imageVector = Icons.Rounded.DeleteOutline,
                            contentDescription = null,
                            modifier = Modifier.size(IDrugSpacing.md)
                        )
                        if (LocalDensity.current.fontScale < 1.5f) {
                            Spacer(Modifier.width(IDrugSpacing.xs))
                            Text(stringResource(R.string.account_device_unlink))
                        }
                    }
                }
            }
        }
    }
}

private fun AccountDeviceState.labelResource(): Int = when (this) {
    AccountDeviceState.ACTIVE -> R.string.account_device_state_active
    AccountDeviceState.SYNCING -> R.string.account_device_state_syncing
    AccountDeviceState.REMOVING -> R.string.account_device_state_removing
}

internal fun formatAccountDeviceTimestamp(raw: String?, locale: Locale): String? {
    if (raw.isNullOrBlank()) return null
    val instant = runCatching { Instant.parse(raw) }
        .recoverCatching { OffsetDateTime.parse(raw).toInstant() }
        .getOrNull()
        ?: return null
    return runCatching {
        DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM)
            .withLocale(locale)
            .withZone(ZoneId.systemDefault())
            .format(instant)
    }.getOrNull()
}

@Composable
private fun LinkedAccountsSection(
    snapshot: AccountSnapshot,
    authWorking: Boolean,
    onGoogle: () -> Unit,
    telegramAvailable: Boolean,
    telegramWorking: Boolean,
    onTelegram: () -> Unit
) {
    Column(
        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
    ) {
        SectionLabel(stringResource(R.string.account_linked_accounts))
        Column(verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)) {
            LinkedAccountRow(
                index = 0,
                count = if (telegramAvailable) 2 else 1,
                logo = {
                    Image(
                        painter = painterResource(R.drawable.ic_google_g),
                        contentDescription = null,
                        modifier = Modifier.size(IDrugSpacing.lg)
                    )
                },
                title = "Google",
                linked = snapshot.googleLinked,
                working = authWorking,
                onClick = onGoogle
            )
            if (telegramAvailable) {
                LinkedAccountRow(
                    index = 1,
                    count = 2,
                    logo = { Icon(Icons.AutoMirrored.Rounded.Send, null) },
                    title = "Telegram",
                    linked = snapshot.telegramLinked,
                    supporting = snapshot.telegramId?.let { "ID $it" },
                    working = telegramWorking,
                    onClick = onTelegram
                )
            }
        }
    }
}

@Composable
private fun LinkedAccountRow(
    index: Int,
    count: Int,
    logo: @Composable () -> Unit,
    title: String,
    linked: Boolean,
    supporting: String? = null,
    working: Boolean,
    onClick: () -> Unit
) {
    val linkLabel = stringResource(R.string.account_link)
    val status = stringResource(if (linked) R.string.account_linked else R.string.account_not_linked)
    SegmentedListItem(
        shapes = ListItemDefaults.segmentedShapes(index, count),
        colors = ListItemDefaults.segmentedColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
        leadingContent = logo,
        supportingContent = { Text(supporting ?: status) },
        trailingContent = {
            when {
                linked -> Icon(
                    imageVector = Icons.Rounded.CheckCircle,
                    contentDescription = if (supporting != null) status else null,
                    tint = MaterialTheme.colorScheme.primary
                )
                working -> LoadingIndicator(Modifier.size(IDrugSpacing.lg))
                else -> TextButton(
                    onClick = onClick,
                    modifier = Modifier.heightIn(min = IDrugSize.touchTarget)
                        .semantics { contentDescription = "$linkLabel $title" }
                ) { Text(linkLabel) }
            }
        }
    ) {
        Text(title, style = MaterialTheme.typography.titleMediumEmphasized)
    }
}

@Composable
private fun PaymentSection(
    options: List<PaymentOption>,
    working: Boolean,
    onValidatePromo: suspend (Int, String) -> PromoQuote,
    onPay: (Int, String) -> Unit
) {
    val promoFallbackError = stringResource(R.string.account_promo_error)
    var selectedDays by rememberSaveable {
        mutableIntStateOf(options.firstOrNull()?.days ?: 0)
    }
    var promoCode by remember { mutableStateOf("") }
    var promoWorking by remember { mutableStateOf(false) }
    var promoQuote by remember(options) { mutableStateOf<PromoQuote?>(null) }
    var promoError by remember { mutableStateOf<String?>(null) }
    var promoValidationRequested by remember { mutableStateOf(false) }
    var promoValidationAttempt by remember { mutableIntStateOf(0) }
    val currentValidatePromo by rememberUpdatedState(onValidatePromo)
    LaunchedEffect(options) {
        if (options.none { it.days == selectedDays }) {
            selectedDays = options.firstOrNull()?.days ?: 0
            promoQuote = null
        }
    }
    val appliedPromo = promoQuote?.takeIf {
        it.days == selectedDays && it.code.equals(promoCode.trim(), ignoreCase = true)
    }
    val selectedPrice = options.firstOrNull { it.days == selectedDays }?.priceRub
    val canApplyPromo = promoCode.isNotBlank() && selectedDays > 0 && !working && !promoWorking &&
        appliedPromo == null

    LaunchedEffect(options, selectedDays, promoCode, promoValidationAttempt) {
        if (!promoValidationRequested || selectedDays <= 0 || promoCode.isBlank()) return@LaunchedEffect
        promoWorking = true
        promoError = null
        promoQuote = null
        try {
            promoQuote = currentValidatePromo(selectedDays, promoCode.trim())
        } catch (failure: CancellationException) {
            throw failure
        } catch (failure: Exception) {
            promoError = failure.message ?: promoFallbackError
        } finally {
            promoWorking = false
        }
    }

    Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)) {
        SectionLabel(stringResource(R.string.account_payment_title))
        if (options.isEmpty()) {
            Surface(
                modifier = Modifier.fillMaxWidth(),
                shape = MaterialTheme.shapes.extraLarge,
                color = MaterialTheme.colorScheme.surfaceContainerLow
            ) {
                Text(
                    text = stringResource(R.string.account_payment_unavailable),
                    modifier = Modifier.padding(IDrugSpacing.md),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
        } else {
            Surface(
                modifier = Modifier.fillMaxWidth(),
                shape = MaterialTheme.shapes.extraLarge,
                color = MaterialTheme.colorScheme.surfaceContainerLow
            ) {
                Column(
                    modifier = Modifier.padding(IDrugSpacing.md),
                    verticalArrangement = Arrangement.spacedBy(IDrugSpacing.md)
                ) {
                    Row(
                        modifier = Modifier.padding(bottom = 14.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
                    ) {
                        Surface(
                            shape = CircleShape,
                            color = MaterialTheme.colorScheme.primaryContainer,
                            contentColor = MaterialTheme.colorScheme.onPrimaryContainer
                        ) {
                            Icon(
                                imageVector = Icons.Rounded.Payment,
                                contentDescription = null,
                                modifier = Modifier
                                    .padding(IDrugSpacing.sm)
                                    .size(IDrugSpacing.lg)
                            )
                        }
                        Text(
                            text = stringResource(R.string.account_payment_support),
                            modifier = Modifier.weight(1f).padding(end = 54.dp),
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }

                    PaymentPlanSelector(
                        options = options,
                        selectedDays = selectedDays,
                        promoApplied = appliedPromo != null,
                        enabled = !working,
                        onSelect = {
                            selectedDays = it
                            promoQuote = null
                            promoError = null
                        }
                    )

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        OutlinedTextField(
                            value = promoCode,
                            onValueChange = { value ->
                                promoCode = value.take(64)
                                promoValidationRequested = false
                                promoQuote = null
                                promoError = null
                            },
                            label = { Text(stringResource(R.string.account_promo_code)) },
                            placeholder = { Text(stringResource(R.string.account_promo_optional)) },
                            singleLine = true,
                            isError = promoError != null,
                            shape = MaterialTheme.shapes.medium,
                            enabled = !working && !promoWorking,
                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Done),
                            keyboardActions = KeyboardActions(onDone = {
                                if (canApplyPromo) {
                                    promoValidationRequested = true
                                    promoValidationAttempt++
                                }
                            }),
                            modifier = Modifier.weight(1f),
                        )
                        FilledTonalIconButton(
                            onClick = {
                                if (canApplyPromo) {
                                    promoValidationRequested = true
                                    promoValidationAttempt++
                                }
                            },
                            enabled = canApplyPromo || promoWorking,
                            modifier = Modifier.size(56.dp)
                        ) {
                            if (promoWorking) {
                                LoadingIndicator(modifier = Modifier.size(IDrugSpacing.md))
                            } else {
                                Icon(
                                    imageVector = if (appliedPromo != null) Icons.Rounded.CheckCircle else Icons.Rounded.Check,
                                    contentDescription = stringResource(
                                        if (appliedPromo != null) R.string.account_promo_confirmed
                                        else R.string.account_promo_apply
                                    )
                                )
                            }
                        }
                    }
                    if (appliedPromo != null) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
                        ) {
                            if (appliedPromo.discountRub > 0 && selectedPrice != null) Text(
                                text = stringResource(R.string.account_price_rub, selectedPrice),
                                style = MaterialTheme.typography.bodyLarge,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                                textDecoration = TextDecoration.LineThrough
                            )
                            Text(
                                text = stringResource(R.string.account_promo_total, appliedPromo.finalPriceRub),
                                color = MaterialTheme.colorScheme.primary,
                                style = MaterialTheme.typography.headlineSmallEmphasized,
                                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }
                            )
                        }
                        if (appliedPromo.discountRub > 0) Text(
                            text = stringResource(R.string.account_promo_discount, appliedPromo.discountRub),
                            color = MaterialTheme.colorScheme.primary,
                            style = MaterialTheme.typography.bodySmall,
                        )
                        if (appliedPromo.bonusDays > 0) Text(
                            text = stringResource(R.string.account_promo_bonus_days, appliedPromo.bonusDays),
                            color = MaterialTheme.colorScheme.primary,
                            style = MaterialTheme.typography.bodySmall,
                        )
                    }
                    if (promoError != null) Text(
                        text = promoError.orEmpty(),
                        color = MaterialTheme.colorScheme.error,
                        style = MaterialTheme.typography.bodySmall,
                    )

                    Button(
                        onClick = { onPay(selectedDays, appliedPromo?.code.orEmpty()) },
                        shapes = ButtonDefaults.shapesFor(56.dp),
                        enabled = selectedDays > 0 && !working && !promoWorking &&
                            (promoCode.isBlank() || appliedPromo != null),
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = 56.dp),
                        contentPadding = ButtonDefaults.contentPaddingFor(56.dp)
                    ) {
                        if (working) {
                            LoadingIndicator(
                                modifier = Modifier.size(IDrugSpacing.md),
                                color = MaterialTheme.colorScheme.onPrimary
                            )
                        } else {
                            Text(
                                text = if (appliedPromo != null) {
                                    stringResource(R.string.account_continue_payment_total, appliedPromo.finalPriceRub)
                                } else {
                                    stringResource(R.string.account_continue_payment)
                                },
                                modifier = Modifier.weight(1f),
                                textAlign = TextAlign.Start
                            )
                            Icon(
                                imageVector = Icons.AutoMirrored.Rounded.KeyboardArrowRight,
                                contentDescription = null,
                                modifier = Modifier.size(IDrugSpacing.lg)
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun PaymentPlanSelector(
    options: List<PaymentOption>,
    selectedDays: Int,
    promoApplied: Boolean,
    enabled: Boolean,
    onSelect: (Int) -> Unit
) {
    val selectedOption = options.firstOrNull { it.days == selectedDays } ?: options.first()
    val fontScale = LocalDensity.current.fontScale

    BoxWithConstraints(Modifier.fillMaxWidth()) {
        val stackOptions = shouldStackPaymentOptions(
            availableWidthDp = maxWidth.value.toInt(),
            fontScale = fontScale,
            optionCount = options.size
        )
        if (stackOptions) {
            PaymentPlanRows(
                options = options,
                selectedDays = selectedDays,
                enabled = enabled,
                onSelect = onSelect
            )
        } else {
            Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)) {
                Row(
                    modifier = Modifier.fillMaxWidth().selectableGroup(),
                    horizontalArrangement = Arrangement.spacedBy(ButtonGroupDefaults.ConnectedSpaceBetween)
                ) {
                    options.forEachIndexed { index, option ->
                        val checked = option.days == selectedDays
                        ToggleButton(
                            checked = checked,
                            onCheckedChange = { onSelect(option.days) },
                            enabled = enabled,
                            shapes = when (index) {
                                0 -> ButtonGroupDefaults.connectedLeadingButtonShapes()
                                options.lastIndex -> ButtonGroupDefaults.connectedTrailingButtonShapes()
                                else -> ButtonGroupDefaults.connectedMiddleButtonShapes()
                            },
                            modifier = Modifier.weight(1f).heightIn(min = IDrugSize.touchTarget)
                                .semantics {
                                    role = Role.RadioButton
                                    selected = checked
                                },
                            contentPadding = PaddingValues(horizontal = IDrugSpacing.xxs, vertical = IDrugSpacing.xs)
                        ) {
                            Text(
                                text = option.label,
                                style = MaterialTheme.typography.labelLarge,
                                textAlign = TextAlign.Center
                            )
                        }
                    }
                }
                if (!promoApplied) Text(
                    text = stringResource(R.string.account_price_rub, selectedOption.priceRub),
                    style = MaterialTheme.typography.headlineSmallEmphasized,
                    color = MaterialTheme.colorScheme.primary
                )
            }
        }
    }
}

@Composable
private fun PaymentPlanRows(
    options: List<PaymentOption>,
    selectedDays: Int,
    enabled: Boolean,
    onSelect: (Int) -> Unit
) {
    val colors = MaterialTheme.colorScheme
    Column(
        modifier = Modifier.fillMaxWidth().selectableGroup(),
        verticalArrangement = Arrangement.spacedBy(ListItemDefaults.SegmentedGap)
    ) {
        options.forEachIndexed { index, option ->
            val checked = option.days == selectedDays
            SegmentedListItem(
                selected = checked,
                enabled = enabled,
                onClick = { onSelect(option.days) },
                modifier = Modifier.semantics { role = Role.RadioButton },
                shapes = ListItemDefaults.segmentedShapes(index, options.size),
                colors = ListItemDefaults.segmentedColors(
                    containerColor = colors.surfaceContainerHigh,
                    selectedContainerColor = colors.primaryContainer,
                    selectedContentColor = colors.onPrimaryContainer,
                    selectedSupportingContentColor = colors.onPrimaryContainer
                ),
                supportingContent = {
                    Text(
                        text = stringResource(R.string.account_price_rub, option.priceRub),
                        style = MaterialTheme.typography.bodyLarge
                    )
                },
                trailingContent = { RadioButton(selected = checked, onClick = null, enabled = enabled) }
            ) {
                Text(option.label, style = MaterialTheme.typography.titleMediumEmphasized)
            }
        }
    }
}

@Composable
private fun SectionLabel(text: String) {
    Text(
        text = text,
        modifier = Modifier
            .padding(horizontal = IDrugSpacing.xs)
            .semantics { heading() },
        style = MaterialTheme.typography.titleMediumEmphasized,
        color = MaterialTheme.colorScheme.primary
    )
}

private fun safeHttps(raw: String?): String? {
    val uri = runCatching { URI(raw.orEmpty()) }.getOrNull()
    return raw?.takeIf {
        uri?.scheme.equals("https", ignoreCase = true) && !uri?.host.isNullOrBlank()
    }
}
