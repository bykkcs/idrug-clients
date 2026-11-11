@file:OptIn(
    androidx.compose.material3.ExperimentalMaterial3Api::class,
    androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class
)

package pw.idrug.connections.home

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.shape.CornerSize
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.ContentCopy
import androidx.compose.material.icons.rounded.Group
import androidx.compose.material.icons.rounded.Refresh
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.Alignment
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import java.text.NumberFormat
import java.util.Currency
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import pw.idrug.connections.Application
import pw.idrug.connections.R
import pw.idrug.connections.referral.ReferralRepository
import pw.idrug.connections.referral.ReferralSnapshot
import pw.idrug.connections.referral.ReferralMember
import pw.idrug.connections.ui.theme.IDrugExpressiveTheme
import pw.idrug.connections.ui.theme.IDrugSize
import pw.idrug.connections.ui.theme.IDrugSpacing

/** Account owns opening; this sheet owns its list, loading and retry state. */
@Composable
internal fun ReferralsSheet(onDismiss: () -> Unit) {
    val context = LocalContext.current
    val repository = remember { ReferralRepository(context, Application.getHttpClient()) }
    var snapshot by remember { mutableStateOf<ReferralSnapshot?>(null) }
    var loading by remember { mutableStateOf(true) }
    var failed by remember { mutableStateOf(false) }
    var refresh by remember { mutableIntStateOf(0) }
    var copied by remember { mutableStateOf(false) }
    var shareFailed by remember { mutableStateOf(false) }
    LaunchedEffect(copied) {
        if (copied) {
            delay(2500)
            copied = false
        }
    }
    LaunchedEffect(refresh) {
        loading = true
        failed = false
        try {
            repository.claimPending()
            snapshot = repository.load()
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            failed = true
        } finally {
            loading = false
        }
    }
    ProfileSheetScaffold(
        title = stringResource(R.string.referrals_hero_title),
        subtitle = stringResource(R.string.referrals_support),
        icon = Icons.Rounded.Group,
        onDismiss = onDismiss,
        stableHeight = true,
        actions = {
            IconButton(onClick = { if (!loading) refresh++ }, enabled = !loading) {
                if (loading) LoadingIndicator(Modifier.size(IDrugSpacing.xl))
                else Icon(Icons.Rounded.Refresh, stringResource(R.string.referrals_refresh))
            }
        }
    ) {
        ReferralsContent(
            snapshot = snapshot, loading = loading, failed = failed,
            copied = copied, shareFailed = shareFailed,
            onRefresh = { if (!loading) refresh++ },
            onShare = {
                snapshot?.let { data ->
                    shareFailed = false
                    val send = Intent(Intent.ACTION_SEND).setType("text/plain")
                        .putExtra(Intent.EXTRA_TEXT, data.url)
                    try { context.startActivity(Intent.createChooser(send, null)) }
                    catch (_: android.content.ActivityNotFoundException) { shareFailed = true }
                }
            },
            onCopy = {
                snapshot?.let { data ->
                    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
                    clipboard.setPrimaryClip(ClipData.newPlainText("iDrug", data.url))
                    copied = true
                    shareFailed = false
                }
            }
        )
    }
}

/** Presentation only: Account still owns the modal; no navigation or API work here. */
@Composable
private fun ReferralsContent(
    snapshot: ReferralSnapshot?, loading: Boolean, failed: Boolean,
    copied: Boolean, shareFailed: Boolean,
    onRefresh: () -> Unit, onShare: () -> Unit, onCopy: () -> Unit
) {
    val locale = LocalConfiguration.current.locales[0]
    val money = remember(locale) {
        NumberFormat.getCurrencyInstance(locale).apply { currency = Currency.getInstance("RUB") }
    }
    val numbers = remember(locale) { NumberFormat.getIntegerInstance(locale) }
    Column(Modifier.fillMaxWidth()) {
        LazyColumn(
            modifier = Modifier.fillMaxWidth(),
            contentPadding = PaddingValues(
                start = IDrugSpacing.lg, end = IDrugSpacing.lg,
                top = IDrugSpacing.md, bottom = IDrugSpacing.xl
            ),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
        ) {
            if (failed) item {
                Surface(
                    shape = MaterialTheme.shapes.large,
                    color = MaterialTheme.colorScheme.errorContainer,
                    contentColor = MaterialTheme.colorScheme.onErrorContainer
                ) {
                    Text(
                        stringResource(R.string.referrals_error),
                        Modifier.fillMaxWidth().padding(IDrugSpacing.md)
                            .semantics { liveRegion = LiveRegionMode.Polite },
                        style = MaterialTheme.typography.bodyMedium
                    )
                }
            }
            if (snapshot == null && loading) item {
                Text(
                    stringResource(R.string.referrals_loading),
                    Modifier.padding(vertical = IDrugSpacing.xl)
                        .semantics { liveRegion = LiveRegionMode.Polite },
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
            snapshot?.let { data ->
                item {
                    Surface(
                        modifier = Modifier.padding(bottom = IDrugSpacing.sm),
                        shape = MaterialTheme.shapes.extraLarge,
                        color = MaterialTheme.colorScheme.surfaceContainerHigh
                    ) {
                        Column(
                            Modifier.fillMaxWidth().padding(IDrugSpacing.lg),
                            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.md)
                        ) {
                            Text(
                                stringResource(when {
                                    data.paidCount >= 16 -> R.string.referrals_tier_ambassador
                                    data.paidCount >= 6 -> R.string.referrals_tier_active
                                    else -> R.string.referrals_tier_partner
                                }),
                                style = MaterialTheme.typography.labelLarge,
                                color = MaterialTheme.colorScheme.primary,
                            )
                            Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)) {
                                Text(stringResource(R.string.referrals_balance_label),
                                    style = MaterialTheme.typography.labelLarge,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant)
                                Text(money.format(data.balanceKopecks / 100.0),
                                    style = MaterialTheme.typography.displaySmall,
                                    color = MaterialTheme.colorScheme.primary)
                            }
                            Text(stringResource(R.string.referrals_reward, data.commissionPercent),
                                style = MaterialTheme.typography.bodyLarge)
                            if (!data.withdrawalsAvailable) {
                                Text(
                                    stringResource(R.string.referrals_withdrawal_unavailable),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                            GroupDivider()
                            BoxWithConstraints(Modifier.fillMaxWidth()) {
                                val stack = shouldStackReferralStats(maxWidth.value, LocalDensity.current.fontScale)
                                if (stack) Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.md)) {
                                    ReferralStat(stringResource(R.string.referrals_invited_label), numbers.format(data.count))
                                    ReferralStat(stringResource(R.string.referrals_earned_label), money.format(data.earnedKopecks / 100.0))
                                } else Row(horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.lg)) {
                                    Box(Modifier.weight(1f)) {
                                        ReferralStat(stringResource(R.string.referrals_invited_label), numbers.format(data.count))
                                    }
                                    Box(Modifier.weight(1f)) {
                                        ReferralStat(stringResource(R.string.referrals_earned_label), money.format(data.earnedKopecks / 100.0))
                                    }
                                }
                            }
                            Text(
                                stringResource(R.string.referrals_paid_count, numbers.format(data.paidCount)),
                                style = MaterialTheme.typography.bodyMedium,
                            )
                            if (data.monthlyPriceRub > 0) {
                                val exampleRub = 5L * data.monthlyPriceRub * data.commissionPercent / 100
                                Text(
                                    stringResource(
                                        R.string.referrals_example,
                                        numbers.format(data.monthlyPriceRub),
                                        money.format(exampleRub),
                                    ),
                                    style = MaterialTheme.typography.bodyMedium,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                                Text(
                                    stringResource(R.string.referrals_example_disclaimer),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                                )
                            }
                        }
                    }
                }
                item {
                    Button(
                        onClick = onShare,
                        modifier = Modifier.fillMaxWidth().heightIn(min = IDrugSize.touchTarget),
                        contentPadding = PaddingValues(horizontal = IDrugSpacing.lg, vertical = IDrugSpacing.md),
                        shapes = ButtonDefaults.shapes()
                    ) {
                        Icon(Icons.AutoMirrored.Rounded.Send, contentDescription = null)
                        Spacer(Modifier.width(IDrugSpacing.xs))
                        Text(stringResource(R.string.referrals_share))
                    }
                    Row(
                        Modifier.fillMaxWidth().padding(top = IDrugSpacing.xs),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        androidx.compose.foundation.text.selection.SelectionContainer(Modifier.weight(1f)) {
                            Text(data.url,
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                        IconButton(onClick = onCopy) {
                            Icon(
                                if (copied) Icons.Rounded.Check else Icons.Rounded.ContentCopy,
                                stringResource(if (copied) R.string.referrals_copied else R.string.referrals_copy),
                                tint = if (copied) MaterialTheme.colorScheme.primary else LocalContentColor.current,
                                modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }
                            )
                        }
                    }
                    if (shareFailed) Text(
                        stringResource(R.string.referrals_share_error),
                        color = MaterialTheme.colorScheme.error,
                        style = MaterialTheme.typography.bodyMedium,
                        modifier = Modifier.semantics { liveRegion = LiveRegionMode.Polite }
                    )
                }
                item {
                    Text(stringResource(R.string.referrals_members),
                        Modifier.padding(top = IDrugSpacing.md, bottom = IDrugSpacing.sm).semantics { heading() },
                        style = MaterialTheme.typography.titleLarge)
                }
                if (data.members.isEmpty()) item {
                    Surface(shape = MaterialTheme.shapes.extraLarge,
                        color = MaterialTheme.colorScheme.surfaceContainerLow) {
                        Column(Modifier.fillMaxWidth().padding(IDrugSpacing.lg),
                            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)) {
                            Icon(Icons.Rounded.Group, null, tint = MaterialTheme.colorScheme.onSurfaceVariant)
                            Text(stringResource(R.string.referrals_empty),
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant)
                        }
                    }
                }
                itemsIndexed(data.members) { index, member ->
                    val outer = MaterialTheme.shapes.extraLarge
                    val inner = CornerSize(IDrugSpacing.xxs)
                    val rowShape = outer.copy(
                        topStart = if (index == 0) outer.topStart else inner,
                        topEnd = if (index == 0) outer.topEnd else inner,
                        bottomStart = if (index == data.members.lastIndex) outer.bottomStart else inner,
                        bottomEnd = if (index == data.members.lastIndex) outer.bottomEnd else inner
                    )
                    ListItem(
                        headlineContent = { Text(member.name) },
                        supportingContent = {
                            Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)) {
                                Text(stringResource(when (member.status) {
                                    "active" -> R.string.referrals_active
                                    "expired" -> R.string.referrals_expired
                                    else -> R.string.referrals_registered
                                }))
                                Text(stringResource(R.string.referrals_earned, money.format(member.commissionKopecks / 100.0)))
                            }
                        },
                        leadingContent = {
                            Surface(shape = MaterialTheme.shapes.large,
                                color = MaterialTheme.colorScheme.secondaryContainer,
                                contentColor = MaterialTheme.colorScheme.onSecondaryContainer) {
                                Box(Modifier.size(IDrugSize.touchTarget), contentAlignment = Alignment.Center) {
                                    Text(member.name.take(1).uppercase(locale), style = MaterialTheme.typography.titleMedium)
                                }
                            }
                        },
                        colors = ListItemDefaults.colors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
                        modifier = Modifier.fillMaxWidth().clip(rowShape)
                    )
                }
                if (data.count > data.members.size) item {
                    Text(stringResource(R.string.referrals_recent, data.members.size),
                        modifier = Modifier.padding(top = IDrugSpacing.sm),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
    }
}

internal fun shouldStackReferralStats(widthDp: Float, fontScale: Float): Boolean =
    widthDp < 280f || fontScale >= 1.3f

@Composable
private fun ReferralStat(label: String, value: String) {
    Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)) {
        Text(value, style = MaterialTheme.typography.titleLarge)
        Text(label, style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Preview(name = "Referrals · dark", widthDp = 390, heightDp = 840, locale = "ru")
@Preview(name = "Referrals · large text", widthDp = 320, heightDp = 840, fontScale = 2f, locale = "ru")
@Composable
private fun ReferralsPreview() {
    IDrugExpressiveTheme(darkTheme = true, dynamicColor = false) {
        Surface {
            ReferralsContent(
                snapshot = ReferralSnapshot("https://idrug.pw/r/sample", 2, 124050, 348000, 20, 1, 249, false,
                    listOf(ReferralMember("Александр", "active", 248000), ReferralMember("Мария", "registered", 100000))),
                loading = false, failed = false, copied = false, shareFailed = false,
                onRefresh = {}, onShare = {}, onCopy = {}
            )
        }
    }
}

@Preview(name = "Referrals · empty", widthDp = 390, heightDp = 840, locale = "ru")
@Composable
private fun ReferralsEmptyPreview() {
    IDrugExpressiveTheme(darkTheme = false, dynamicColor = false) {
        Surface {
            ReferralsContent(ReferralSnapshot("https://idrug.pw/r/sample", 0, 0, 0, 20, 0, 249, false, emptyList()),
                false, false, false, false, {}, {}, {})
        }
    }
}

@Preview(name = "Referrals · offline", widthDp = 320, locale = "ru")
@Composable
private fun ReferralsErrorPreview() {
    IDrugExpressiveTheme(darkTheme = false, dynamicColor = false) {
        Surface {
            ReferralsContent(null, false, true, false, false, {}, {}, {})
        }
    }
}

@Preview(name = "Referrals · loading", widthDp = 320, locale = "ru")
@Composable
private fun ReferralsLoadingPreview() {
    IDrugExpressiveTheme(darkTheme = true, dynamicColor = false) {
        Surface {
            ReferralsContent(null, true, false, false, false, {}, {}, {})
        }
    }
}
