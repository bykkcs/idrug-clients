@file:OptIn(
    androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class,
    androidx.compose.material3.ExperimentalMaterial3Api::class
)

package pw.idrug.connections.home

import androidx.compose.animation.animateColorAsState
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
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.Logout
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.rounded.AccountCircle
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.ChevronRight
import androidx.compose.material.icons.rounded.Computer
import androidx.compose.material.icons.rounded.DeleteOutline
import androidx.compose.material.icons.rounded.Devices
import androidx.compose.material.icons.rounded.Group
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
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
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
import androidx.compose.ui.Modifier
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalContext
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
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.Dp
import kotlinx.coroutines.CancellationException
import coil3.compose.AsyncImage
import pw.idrug.connections.account.PromoQuote
import java.net.URI
import java.time.Instant
import java.time.OffsetDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import java.util.Locale
import pw.idrug.connections.R
import pw.idrug.connections.account.AccountDevice
import pw.idrug.connections.account.AccountDeviceState
import pw.idrug.connections.account.AccountSnapshot
import pw.idrug.connections.account.canUnlink
import pw.idrug.connections.account.PaymentOption
import pw.idrug.connections.family.FamilyInviteStore
import pw.idrug.connections.ui.theme.IDrugSize
import pw.idrug.connections.ui.theme.IDrugSpacing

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
    IconButton(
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
            color = MaterialTheme.colorScheme.surfaceContainerHighest,
            contentColor = MaterialTheme.colorScheme.onSurfaceVariant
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

@Composable
fun AccountScreen(
    account: AccountUiState,
    authWorking: Boolean,
    onLogin: () -> Unit,
    onRefresh: () -> Unit,
    onRefreshDevices: () -> Unit,
    onDeleteDevice: (String) -> Unit,
    onManageDevices: () -> Unit,
    onCreatePayment: (Int, String) -> Unit,
    onClaimFreeTrial: () -> Unit,
    onValidatePromo: suspend (Int, String) -> PromoQuote,
    onTelegram: () -> Unit,
    bottomContentPadding: Dp,
    familyInviteNonce: Int = 0
) {
    var supportSheetOpen by rememberSaveable { mutableStateOf(false) }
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
                onManageDevices = onManageDevices,
                onCreatePayment = onCreatePayment,
                onClaimFreeTrial = onClaimFreeTrial,
                onValidatePromo = onValidatePromo,
                onTelegram = onTelegram,
                bottomContentPadding = bottomContentPadding,
                familyInviteNonce = familyInviteNonce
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
    val horizontalContentPadding = if (LocalConfiguration.current.screenWidthDp >= 600) {
        IDrugSpacing.lg
    } else {
        IDrugSpacing.md
    }
    LazyColumn(
        modifier = Modifier
            .widthIn(max = IDrugSize.contentMaxWidth)
            .fillMaxWidth()
            .fillMaxHeight(),
        contentPadding = PaddingValues(
            start = horizontalContentPadding,
            top = IDrugSpacing.lg,
            end = horizontalContentPadding,
            bottom = IDrugSpacing.lg + bottomContentPadding
        ),
        verticalArrangement = Arrangement.Center,
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        item {
            Column(
                modifier = Modifier.fillMaxWidth(),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.md)
            ) {
                Surface(
                    shape = CircleShape,
                    color = MaterialTheme.colorScheme.primaryContainer,
                    contentColor = MaterialTheme.colorScheme.onPrimaryContainer
                ) {
                    Icon(
                        imageVector = Icons.Rounded.AccountCircle,
                        contentDescription = null,
                        modifier = Modifier
                            .padding(IDrugSpacing.md)
                            .size(IDrugSpacing.xl)
                    )
                }

                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
                ) {
                    Text(
                        text = stringResource(R.string.account_native_title),
                        style = MaterialTheme.typography.headlineMedium,
                        textAlign = TextAlign.Center
                    )
                    Text(
                        text = stringResource(R.string.account_native_support),
                        style = MaterialTheme.typography.bodyLarge,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        textAlign = TextAlign.Center
                    )
                }

                Button(
                    onClick = onLogin,
                    shapes = ButtonDefaults.shapes(),
                    enabled = !authWorking,
                    modifier = Modifier.heightIn(min = IDrugSize.touchTarget)
                ) {
                    if (authWorking) {
                        LoadingIndicator(
                            modifier = Modifier.size(IDrugSpacing.md),
                            color = MaterialTheme.colorScheme.onPrimary
                        )
                    } else {
                        Image(
                            painter = painterResource(R.drawable.ic_google_g),
                            contentDescription = null,
                            modifier = Modifier.size(IDrugSpacing.md)
                        )
                    }
                    Spacer(Modifier.width(IDrugSpacing.xs))
                    Text(
                        text = stringResource(
                            if (authWorking) R.string.home_google_signing_in
                            else R.string.account_google_sign_in
                        )
                    )
                }

                OutlinedButton(
                    onClick = onSupport,
                    shapes = ButtonDefaults.shapes(),
                    modifier = Modifier.heightIn(min = IDrugSize.touchTarget)
                ) {
                    Icon(Icons.Rounded.SupportAgent, contentDescription = null)
                    Spacer(Modifier.width(IDrugSpacing.xs))
                    Text(stringResource(R.string.support_title))
                }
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
    onManageDevices: () -> Unit,
    onCreatePayment: (Int, String) -> Unit,
    onClaimFreeTrial: () -> Unit,
    onValidatePromo: suspend (Int, String) -> PromoQuote,
    onTelegram: () -> Unit,
    bottomContentPadding: Dp,
    familyInviteNonce: Int
) {
    val snapshot = account.snapshot
    val horizontalContentPadding = if (LocalConfiguration.current.screenWidthDp >= 600) {
        IDrugSpacing.lg
    } else {
        IDrugSpacing.md
    }
    val context = LocalContext.current
    var pendingRemoval by remember { mutableStateOf<AccountDevice?>(null) }
    var devicesSheetOpen by rememberSaveable { mutableStateOf(false) }
    var referralsSheetOpen by rememberSaveable { mutableStateOf(false) }
    var supportSheetOpen by rememberSaveable { mutableStateOf(false) }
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

    if (supportSheetOpen) SupportSheet(onDismiss = { supportSheetOpen = false })
    if (referralsSheetOpen) ReferralsSheet(onDismiss = { referralsSheetOpen = false })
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
                Text(stringResource(R.string.account_device_unlink_support))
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
            subtitle = stringResource(R.string.account_devices_open_support),
            icon = Icons.Rounded.Devices,
            onDismiss = { devicesSheetOpen = false },
            stableHeight = true,
        ) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(rememberScrollState())
                    .padding(
                        start = IDrugSpacing.lg,
                        end = IDrugSpacing.lg,
                        bottom = bottomContentPadding + IDrugSpacing.lg
                    )
            ) {
                AccountDevicesSection(
                    state = account.devices,
                    onRefresh = onRefreshDevices,
                    onUnlink = { pendingRemoval = it }
                )
            }
        }
    }

    Box(modifier = Modifier.fillMaxSize()) {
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
                item(key = "subscription-summary") { SubscriptionSummary(snapshot) }
                if (snapshot.freeTrialAvailable) {
                    item(key = "free-trial") {
                        Button(
                            onClick = onClaimFreeTrial,
                            enabled = !account.working,
                            modifier = Modifier.fillMaxWidth().heightIn(min = IDrugSize.touchTarget),
                            shapes = ButtonDefaults.shapes()
                        ) {
                            Text(stringResource(R.string.account_free_trial_button))
                        }
                    }
                }
                item(key = "devices-launcher") {
                    AccountDevicesLauncher(
                        state = account.devices,
                        warning = account.subscriptionAction != null,
                        onClick = { devicesSheetOpen = true }
                    )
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

        Column(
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
                onClick = { referralsSheetOpen = true },
                containerColor = MaterialTheme.colorScheme.secondaryContainer,
                contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
            ) {
                Icon(
                    Icons.Rounded.GroupAdd,
                    contentDescription = stringResource(R.string.referrals_title),
                )
            }
            FloatingActionButton(
                onClick = { supportSheetOpen = true },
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
private fun SubscriptionSummary(snapshot: AccountSnapshot) {
    val active = snapshot.subscriptionActive
    val containerColor = if (active) {
        MaterialTheme.colorScheme.primaryContainer
    } else {
        MaterialTheme.colorScheme.surfaceContainerHigh
    }
    val contentColor = if (active) {
        MaterialTheme.colorScheme.onPrimaryContainer
    } else {
        MaterialTheme.colorScheme.onSurface
    }

    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.extraLarge,
        color = containerColor,
        contentColor = contentColor
    ) {
        Row(
            modifier = Modifier.padding(IDrugSpacing.lg),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.md)
        ) {
            Surface(
                shape = CircleShape,
                color = contentColor.copy(alpha = 0.10f),
                contentColor = contentColor
            ) {
                Icon(
                    imageVector = if (active) Icons.Rounded.CheckCircle else Icons.Rounded.Shield,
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
                    text = stringResource(
                        if (active) R.string.account_subscription_active
                        else R.string.account_subscription_inactive
                    ),
                    style = MaterialTheme.typography.titleMedium
                )
                if (!active) {
                    Text(
                        text = stringResource(if (snapshot.freeTrialAvailable) R.string.account_free_trial_hint else R.string.account_subscription_inactive_support),
                        style = MaterialTheme.typography.bodyMedium,
                        color = contentColor.copy(alpha = 0.78f)
                    )
                }
            }

            if (active) {
                Column(horizontalAlignment = Alignment.End) {
                    Text(
                        text = snapshot.daysLeft.coerceAtLeast(0).toString(),
                        style = MaterialTheme.typography.headlineMedium,
                        color = MaterialTheme.colorScheme.primary
                    )
                    Text(
                        text = pluralStringResource(
                            R.plurals.account_days_remaining,
                            snapshot.daysLeft.coerceAtLeast(0)
                        ),
                        style = MaterialTheme.typography.labelMedium,
                        color = contentColor.copy(alpha = 0.78f)
                    )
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
    Surface(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 76.dp)
            .semantics { contentDescription = openDescription },
        onClick = onClick,
        shape = MaterialTheme.shapes.extraLarge,
        color = if (warning) MaterialTheme.colorScheme.errorContainer
        else MaterialTheme.colorScheme.surfaceContainerLow,
        contentColor = if (warning) MaterialTheme.colorScheme.onErrorContainer
        else MaterialTheme.colorScheme.onSurface
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.sm),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
        ) {
            Surface(
                shape = CircleShape,
                color = if (warning) MaterialTheme.colorScheme.error
                else MaterialTheme.colorScheme.secondaryContainer,
                contentColor = if (warning) MaterialTheme.colorScheme.onError
                else MaterialTheme.colorScheme.onSecondaryContainer
            ) {
                Icon(
                    imageVector = Icons.Rounded.Devices,
                    contentDescription = null,
                    modifier = Modifier.padding(IDrugSpacing.sm)
                )
            }
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = stringResource(R.string.account_devices_title),
                    style = MaterialTheme.typography.titleMedium
                )
                Text(
                    text = when {
                        warning -> stringResource(R.string.account_devices_open_warning)
                        snapshot != null -> stringResource(
                            R.string.account_devices_usage,
                            snapshot.used,
                            snapshot.limit
                        )
                        state.loading -> stringResource(R.string.account_devices_loading)
                        else -> stringResource(R.string.account_devices_open_support)
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = if (warning) MaterialTheme.colorScheme.onErrorContainer
                    else MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
            Icon(
                imageVector = Icons.Rounded.ChevronRight,
                contentDescription = null
            )
        }
    }
}

@Composable
private fun AccountDevicesSection(
    state: AccountDevicesUiState,
    onRefresh: () -> Unit,
    onUnlink: (AccountDevice) -> Unit
) {
    val snapshot = state.snapshot
    val locale = LocalConfiguration.current.locales[0]

    Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = IDrugSize.touchTarget),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Text(
                text = stringResource(R.string.account_devices_title),
                modifier = Modifier
                    .weight(1f)
                    .padding(horizontal = IDrugSpacing.xs)
                    .semantics { heading() },
                style = MaterialTheme.typography.bodyLarge,
                color = MaterialTheme.colorScheme.primary
            )
            IconButton(
                onClick = onRefresh,
                enabled = !state.loading && state.deletingDeviceIds.isEmpty(),
                modifier = Modifier.size(IDrugSize.touchTarget)
            ) {
                if (state.loading && snapshot != null) {
                    LoadingIndicator(modifier = Modifier.size(IDrugSpacing.md))
                } else {
                    Icon(
                        imageVector = Icons.Rounded.Refresh,
                        contentDescription = stringResource(R.string.account_devices_refresh)
                    )
                }
            }
        }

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
                    snapshot.devices.forEach { device ->
                        AccountDeviceCard(
                            device = device,
                            deleting = device.id in state.deletingDeviceIds,
                            locale = locale,
                            onUnlink = { onUnlink(device) }
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun DeviceUsageSummary(snapshot: pw.idrug.connections.account.AccountDevicesSnapshot) {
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
                    style = MaterialTheme.typography.titleMedium
                )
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
    device: AccountDevice,
    deleting: Boolean,
    locale: Locale,
    onUnlink: () -> Unit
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
            device.os == null -> Icons.Rounded.Devices
            device.os.contains("windows", ignoreCase = true) ||
                device.os.contains("linux", ignoreCase = true) ||
                device.os.contains("mac", ignoreCase = true) -> Icons.Rounded.Computer
            else -> Icons.Rounded.PhoneAndroid
        }
    }

    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.extraLarge,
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
                        style = MaterialTheme.typography.titleMedium,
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
                        Spacer(Modifier.width(IDrugSpacing.xs))
                        Text(stringResource(R.string.account_device_unlink))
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
        Column(Modifier.fillMaxWidth()) {
            Column {
                SettingsSegment(0, if (telegramAvailable) 2 else 1) {
                LinkedAccountRow(
                    iconResource = R.drawable.ic_google_g,
                    title = "Google",
                    linked = snapshot.googleLinked,
                    working = authWorking,
                    onClick = onGoogle
                )
                }
                if (telegramAvailable) {
                    GroupDivider()
                    SettingsSegment(1, 2) {
                    LinkedAccountRow(
                        icon = Icons.AutoMirrored.Rounded.Send,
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
    }
}

@Composable
private fun LinkedAccountRow(
    icon: androidx.compose.ui.graphics.vector.ImageVector? = null,
    iconResource: Int? = null,
    title: String,
    linked: Boolean,
    supporting: String? = null,
    working: Boolean = false,
    onClick: () -> Unit
) {
    val linkLabel = stringResource(R.string.account_link)

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = IDrugSize.touchTarget)
            .padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.sm),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
    ) {
        Surface(
            shape = CircleShape,
            color = MaterialTheme.colorScheme.surfaceContainerHighest,
            contentColor = MaterialTheme.colorScheme.onSurfaceVariant
        ) {
            when {
                iconResource != null -> Image(
                    painter = painterResource(iconResource),
                    contentDescription = null,
                    modifier = Modifier
                        .padding(IDrugSpacing.sm)
                        .size(IDrugSpacing.md)
                )

                icon != null -> Icon(
                    imageVector = icon,
                    contentDescription = null,
                    modifier = Modifier
                        .padding(IDrugSpacing.sm)
                        .size(IDrugSpacing.md)
                )
            }
        }

        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
        ) {
            Text(
                text = title,
                style = MaterialTheme.typography.titleMedium
            )
            Text(
                text = supporting ?: stringResource(
                    if (linked) R.string.account_linked else R.string.account_not_linked
                ),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis
            )
        }

        if (linked) {
            Icon(
                imageVector = Icons.Rounded.CheckCircle,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.primary,
                modifier = Modifier.size(IDrugSpacing.lg)
            )
        } else {
            TextButton(
                onClick = onClick,
                enabled = !working,
                modifier = Modifier.semantics {
                    contentDescription = "$linkLabel $title"
                }
            ) {
                if (working) {
                    LoadingIndicator(modifier = Modifier.size(IDrugSpacing.md))
                } else {
                    Text(linkLabel)
                }
            }
        }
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
    var promoCode by rememberSaveable { mutableStateOf("") }
    var promoWorking by remember { mutableStateOf(false) }
    var promoQuote by remember { mutableStateOf<PromoQuote?>(null) }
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

    LaunchedEffect(selectedDays, promoCode, promoValidationAttempt) {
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
                color = MaterialTheme.colorScheme.surfaceContainer
            ) {
                Column(
                    modifier = Modifier.padding(IDrugSpacing.md),
                    verticalArrangement = Arrangement.spacedBy(IDrugSpacing.md)
                ) {
                    Row(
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
                            modifier = Modifier.weight(1f),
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
                            shape = CircleShape,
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
                                style = MaterialTheme.typography.headlineSmall,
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
                                imageVector = Icons.Rounded.ChevronRight,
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
                SingleChoiceSegmentedButtonRow(
                    modifier = Modifier.fillMaxWidth()
                ) {
                    options.forEachIndexed { index, option ->
                        SegmentedButton(
                            selected = option.days == selectedDays,
                            onClick = { onSelect(option.days) },
                            shape = SegmentedButtonDefaults.itemShape(index, options.size),
                            enabled = enabled,
                            modifier = Modifier.heightIn(min = IDrugSize.touchTarget),
                            contentPadding = PaddingValues(horizontal = 0.dp, vertical = 2.dp),
                            icon = {}
                        ) {
                            Text(
                                text = option.label,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(horizontal = 2.dp),
                                style = MaterialTheme.typography.labelSmall,
                                textAlign = TextAlign.Center,
                                maxLines = 2
                            )
                        }
                    }
                }
                if (!promoApplied) Text(
                    text = stringResource(R.string.account_price_rub, selectedOption.priceRub),
                    style = MaterialTheme.typography.headlineSmall,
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
    val effectsSpec =
        MaterialTheme.motionScheme.fastEffectsSpec<androidx.compose.ui.graphics.Color>()
    Column(Modifier.fillMaxWidth()) {
        Column(Modifier.selectableGroup()) {
            options.forEachIndexed { index, option ->
                val selected = option.days == selectedDays
                val containerColor by animateColorAsState(
                    targetValue = if (selected) {
                        MaterialTheme.colorScheme.secondaryContainer
                    } else {
                        MaterialTheme.colorScheme.surfaceContainerHigh
                    },
                    animationSpec = effectsSpec,
                    label = "payment-option-container"
                )
                Surface(
                    shape = androidx.compose.material3.ListItemDefaults.segmentedShapes(
                        index = index, count = options.size
                    ).shape,
                    color = containerColor,
                    contentColor = if (selected) {
                        MaterialTheme.colorScheme.onSecondaryContainer
                    } else {
                        MaterialTheme.colorScheme.onSurface
                    }
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = 64.dp)
                            .selectable(
                                selected = selected,
                                enabled = enabled,
                                role = Role.RadioButton,
                                onClick = { onSelect(option.days) }
                            )
                            .padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.xs),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
                    ) {
                        RadioButton(
                            selected = selected,
                            enabled = enabled,
                            onClick = null
                        )
                        Text(
                            text = option.label,
                            modifier = Modifier.weight(1f),
                            style = MaterialTheme.typography.titleMedium,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis
                        )
                        Text(
                            text = stringResource(
                                R.string.account_price_rub,
                                option.priceRub
                            ),
                            style = MaterialTheme.typography.labelLarge,
                            maxLines = 1
                        )
                    }
                }
                if (index < options.lastIndex) {
                    GroupDivider(inset = true)
                }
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
        style = MaterialTheme.typography.bodyLarge,
        color = MaterialTheme.colorScheme.primary
    )
}

private fun safeHttps(raw: String?): String? {
    val uri = runCatching { URI(raw.orEmpty()) }.getOrNull()
    return raw?.takeIf {
        uri?.scheme.equals("https", ignoreCase = true) && !uri?.host.isNullOrBlank()
    }
}
