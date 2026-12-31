@file:OptIn(
    androidx.compose.material3.ExperimentalMaterial3Api::class,
    androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class
)
package pw.idrug.home

import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.rounded.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.semantics.*
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.activity.compose.setContent
import androidx.compose.material3.pulltorefresh.PullToRefreshBox
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.launch

/** The installer and the paired router share the same composables and the same login flow. */
internal class StandaloneProfile(host: AccountActivity) {
    private val feedback = SnackbarHostState()
    private val account = ProfileController(host, { text ->
        host.lifecycleScope.launch { feedback.showSnackbar(text) }
    })
    init {
        host.setContent {
            IDrugExpressiveTheme {
                Scaffold(snackbarHost = { SnackbarHost(feedback) }) { insets ->
                    Box(Modifier.padding(insets).consumeWindowInsets(insets)) {
                        ProfileRoute(account, null, onBack = host::finish)
                    }
                }
            }
        }
    }
    fun close() = account.close()
}

@Composable
internal fun ProfileBar(
    data: AccountUiState, busy: Boolean, behavior: TopAppBarScrollBehavior, onLogout: () -> Unit,
    onSettings: (() -> Unit)?, onBack: (() -> Unit)?, tools: ProfileTools? = null
) {
    val colors = TopAppBarDefaults.topAppBarColors(
        containerColor = MaterialTheme.colorScheme.surface,
        scrolledContainerColor = MaterialTheme.colorScheme.surfaceContainer
    )
    val actions: @Composable RowScope.() -> Unit = {
        if (data.loggedIn && tools?.inBar == true) {
            IconButton(onClick = { tools.referrals = true }) {
                Icon(Icons.Rounded.GroupAdd, androidx.compose.ui.res.stringResource(R.string.referrals_title))
            }
            IconButton(onClick = { tools.support = true }) {
                Icon(Icons.Rounded.SupportAgent, androidx.compose.ui.res.stringResource(R.string.support_title))
            }
        }
        if (onSettings != null) {
            FilledTonalIconButton(
                colors = IconButtonDefaults.filledTonalIconButtonColors(
                    containerColor = MaterialTheme.colorScheme.surfaceContainer,
                    contentColor = MaterialTheme.colorScheme.onSurfaceVariant
                ),
                onClick = onSettings
            ) { Icon(Icons.Rounded.Settings, "Настройки") }
        }
    }
    val up: @Composable () -> Unit = {
        if (onBack != null) IconButton(onClick = onBack) { Icon(Icons.AutoMirrored.Rounded.ArrowBack, "Назад") }
    }
    if (data.loggedIn) {
        TwoRowsTopAppBar(
            title = { expanded ->
                AccountTopAppBarTitle(expanded, data, busy, onLogout)
            },
            navigationIcon = up,
            actions = actions,
            expandedHeight = if (LocalDensity.current.fontScale >= 1.5f) 232.dp else 184.dp,
            colors = colors, scrollBehavior = behavior,
            windowInsets = WindowInsets(0)
        )
    } else {
        MediumFlexibleTopAppBar(
            title = { Text("Профиль") }, navigationIcon = up, actions = actions,
            colors = colors, scrollBehavior = behavior, windowInsets = WindowInsets(0)
        )
    }
}

private data class ConfirmAction(val title: String, val detail: String, val ok: String, val act: () -> Unit)

@Composable
internal fun ProfileRoute(
    account: ProfileController,
    router: RouterAccess?,
    onSettings: (() -> Unit)? = null,
    onBack: (() -> Unit)? = null
) {
    val ui = account.ui
    val tools = remember(ui.loggedIn) { ProfileTools() }
    val behavior = key(ui.loggedIn) { TopAppBarDefaults.exitUntilCollapsedScrollBehavior() }
    var prompt by remember { mutableStateOf<ConfirmAction?>(null) }
    val binding = account.binding(router)
    val latestAccess by rememberUpdatedState(router)
    LifecycleResumeEffect(account) {
        account.visible = true
        account.entered(latestAccess, recheck = true)
        onPauseOrDispose { account.visible = false }
    }
    DisposableEffect(account) {
        onDispose { account.cancelLogin() }
    }
    LaunchedEffect(router?.router?.slotName()) {
        account.identify(router?.router)
    }
    LaunchedEffect(ui.loggedIn) { prompt = null }
    Column(Modifier.fillMaxSize().nestedScroll(behavior.nestedScrollConnection)) {
        ProfileBar(ui, account.busy, behavior, onLogout = {
            prompt = ConfirmAction("Выйти на этом телефоне?", "VPN на роутере продолжит работать. Для входа в профиль понадобится подтверждение на idrug.pw.", "Выйти", account::logout)
        }, onSettings, onBack, tools)
        PullToRefreshBox(
            isRefreshing = ui.loading && ui.snapshot != null,
            onRefresh = account::refresh,
            enabled = ui.loggedIn,
            modifier = Modifier.fillMaxSize()
        ) {
            AccountScreen(
                account = ui, authWorking = account.signingIn, onLogin = account::signIn, onRefresh = account::refresh,
                onRefreshDevices = account::refresh, onDeleteDevice = account::unlink,
                onCreatePayment = { days, code ->
                    account.preparePayment(days, code)?.let { order ->
                        prompt = ConfirmAction("Продлить подписку?", order.offer.label() + " · " + order.amount + " ₽. Для оплаты откроется MulenPay.",
                            "К оплате") { account.pay(order) }
                    }
                },
                onClaimFreeTrial = {
                    prompt = ConfirmAction("Подключить тариф Free?", "Бесплатный тариф предназначен для телефона. Для подключения роутера нужна полная подписка.", "Подключить", account::free)
                },
                onValidatePromo = account::validatePromo, onTelegram = account::telegram,
                bottomContentPadding = 0.dp, tools = tools
            ) { embedded ->
                if (router != null && binding != null) RouterSubscriptionRow(binding, account.busy, embedded) {
                    val verb = binding.action ?: return@RouterSubscriptionRow
                    val slots = if (binding.linked) "Используем существующее место в подписке."
                        else "Передадим iDrug модель и идентификатор роутера. Он займёт одно место в подписке."
                    val warning = if (router.installed) " Ключ на роутере будет заменён. Он мог принадлежать другому аккаунту." else ""
                    prompt = ConfirmAction(verb + "?", slots + warning + " Включится VPN для всего дома.", verb) {
                        latestAccess?.takeIf { it.router.slotName() == router.router.slotName() && it.installed == router.installed }
                            ?.let { account.connect(it, binding) }
                    }
                }
            }
        }
    }
    if (account.signingIn) AlertDialog(
        onDismissRequest = account::cancelLogin, title = { Text("Подтвердите вход") },
        text = { Text("Завершите вход на idrug.pw и вернитесь в приложение.") },
        confirmButton = { Button(onClick = account::resumeLogin) { Text("Ко входу") } },
        dismissButton = { TextButton(onClick = account::cancelLogin) { Text("Отмена") } }
    )
    prompt?.let { dialog ->
        AlertDialog(onDismissRequest = { prompt = null }, title = { Text(dialog.title) }, text = { Text(dialog.detail, Modifier.verticalScroll(rememberScrollState())) },
            confirmButton = { Button(onClick = { prompt = null; dialog.act() }, enabled = !account.busy) { Text(dialog.ok) } },
            dismissButton = { TextButton(onClick = { prompt = null }) { Text("Отмена") } })
    }
}

@Composable
internal fun RouterSubscriptionRow(binding: BindingLine, busy: Boolean, embedded: Boolean = false, click: () -> Unit) {
    if (embedded) {
        Text("Домашние устройства не занимают места в подписке.", style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant)
        if (binding.action != null) OutlinedButton(onClick = click, enabled = !busy) {
            Text(binding.action)
        } else Text(binding.hint,style = MaterialTheme.typography.bodyMedium)
        return
    }
    val available = binding.action != null
    val label: @Composable () -> Unit = { Text(binding.title, style = MaterialTheme.typography.titleMediumEmphasized) }
    val leading: @Composable () -> Unit = { Icon(Icons.Rounded.Router, null) }
    val hint: @Composable () -> Unit = {
        Column {
            Text(binding.hint)
            binding.action?.let { Text(it, color = MaterialTheme.colorScheme.primary, style = MaterialTheme.typography.labelLarge) }
        }
    }
    if (available)
        SegmentedListItem(onClick = click, enabled = !busy, leadingContent = leading,
            shapes = ListItemDefaults.segmentedShapes(0, 1),
            colors = ListItemDefaults.segmentedColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
                leadingContentColor = MaterialTheme.colorScheme.primary),
            supportingContent = hint, trailingContent = { Icon(Icons.AutoMirrored.Rounded.KeyboardArrowRight, null) },
            content = label)
    else SegmentedListItem(leadingContent = leading, shapes = ListItemDefaults.segmentedShapes(0, 1),
        colors = ListItemDefaults.segmentedColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
        supportingContent = hint, content = label)
}
