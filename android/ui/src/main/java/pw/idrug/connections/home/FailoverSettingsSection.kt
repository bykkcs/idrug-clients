@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)

package pw.idrug.connections.home

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowForward
import androidx.compose.material.icons.rounded.ArrowDownward
import androidx.compose.material.icons.rounded.ArrowUpward
import androidx.compose.material.icons.rounded.SwapHoriz
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import pw.idrug.connections.R
import pw.idrug.connections.connection.AutoFailoverSettings
import pw.idrug.connections.play.PlayTunnelPolicy
import pw.idrug.connections.ui.theme.IDrugSize
import pw.idrug.connections.ui.theme.IDrugSpacing

/** Root settings owns scrolling/app bar/snackbar. Only the reserve picker is local transient state. */
@Composable
internal fun FailoverSettingsSection(
    settings: ConnectionSettingsUi,
    locations: List<ConnectionLocationUi>,
    onBooleanSetting: (String, Boolean) -> Unit,
    onReserves: (List<String>) -> Unit
) {
    var picking by rememberSaveable { mutableStateOf(false) }
    val variants = remember(locations) {
        locations.flatMap { it.variants }.distinctBy { it.id }
            .filter { PlayTunnelPolicy.accepts(it.configuration) }
    }
    val available = remember(variants) { variants.associateBy { it.id } }
    val blocked = remember(locations) {
        locations.filter { it.blocked }.flatMap { it.variants }.map { it.id }.toSet()
    }
    val blockedLabels = remember(locations) {
        locations.filter { it.blocked }.flatMap { location ->
            val label = when {
                location.deviceLimitBlocked -> R.string.subscription_device_limit_label
                location.accountBlockReason == pw.idrug.connections.connection.AccountSubscriptionBlockReason.RENEW_REQUIRED ->
                    R.string.saved_subscription_renew_label
                else -> R.string.saved_subscription_sign_in_label
            }
            location.variants.map { it.id to label }
        }.toMap()
    }
    val selected = settings.failoverReserves.filter { it in available }
    SettingsSection(title = stringResource(R.string.failover_section)) {
        SettingsSegment(0, 2) {
        SettingSwitchRow(
            icon = Icons.Rounded.SwapHoriz,
            title = stringResource(R.string.failover_title),
            support = stringResource(R.string.failover_support),
            checked = settings.autoFailoverEnabled,
            onChecked = { enabled ->
                onBooleanSetting(AutoFailoverSettings.ENABLED, enabled)
                if (enabled && selected.isEmpty()) picking = true
            }
        )
        }
        GroupDivider()
        SettingsSegment(1, 2) {
        SettingActionRow(
            icon = Icons.AutoMirrored.Rounded.ArrowForward,
            title = stringResource(R.string.failover_reserves),
            support = if (selected.isEmpty()) stringResource(R.string.failover_choose)
                else stringResource(R.string.failover_selected, selected.size),
            onClick = { picking = true }
        )
        }
        Text(
            stringResource(R.string.failover_note),
            modifier = Modifier.padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.sm),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant
        )
    }
    if (picking) {
        val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
        val scope = rememberCoroutineScope()
        var closing by remember { mutableStateOf(false) }
        val closeSheet: () -> Unit = {
            if (!closing) {
                closing = true
                scope.launch {
                    sheetState.hide()
                    if (!sheetState.isVisible) picking = false else closing = false
                }
            }
        }
        ModalBottomSheet(
            onDismissRequest = closeSheet,
            sheetState = sheetState
        ) {
            val ordered = selected.mapNotNull(available::get) + variants.filter { it.id !in selected }
            LazyColumn(
                modifier = Modifier.fillMaxWidth().weight(1f, fill = false),
                contentPadding = PaddingValues(start = IDrugSpacing.md, end = IDrugSpacing.md, bottom = IDrugSpacing.lg),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
            ) {
                item {
                    Text(stringResource(R.string.failover_reserves),
                        style = MaterialTheme.typography.headlineSmall,
                        modifier = Modifier.semantics { heading() })
                    Text(stringResource(R.string.failover_picker_support),
                        modifier = Modifier.padding(top = IDrugSpacing.sm, bottom = IDrugSpacing.md),
                        style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                if (ordered.isEmpty()) item {
                    Text(stringResource(R.string.failover_empty), modifier = Modifier.padding(vertical = IDrugSpacing.lg),
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                items(ordered, key = { it.id }) { variant ->
                    val index = selected.indexOf(variant.id)
                    val checked = index >= 0
                    Surface(
                        shape = MaterialTheme.shapes.large,
                        color = if (checked) MaterialTheme.colorScheme.secondaryContainer else MaterialTheme.colorScheme.surfaceContainerLow,
                        modifier = Modifier.fillMaxWidth().animateItem()
                    ) {
                        Column {
                            Row(
                                modifier = Modifier.fillMaxWidth()
                                    .defaultMinSize(minHeight = IDrugSize.touchTarget)
                                    .toggleable(checked, enabled = variant.id !in blocked || checked, role = Role.Checkbox) {
                                        onReserves(if (it) selected + variant.id else selected - variant.id)
                                    }.padding(IDrugSpacing.sm),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
                            ) {
                                Checkbox(checked = checked, onCheckedChange = null, enabled = variant.id !in blocked || checked)
                                Column(Modifier.weight(1f)) {
                                    Text(variant.configuration.name.ifBlank { variant.profileName }, style = MaterialTheme.typography.titleMedium)
                                    Text(if (variant.id in blocked) stringResource(blockedLabels[variant.id]
                                        ?: R.string.saved_subscription_access_blocked)
                                        else "${variant.configuration.outboundProtocol.displayName} · ${variant.transportLabel}",
                                        style = MaterialTheme.typography.bodySmall,
                                        color = if (checked) MaterialTheme.colorScheme.onSecondaryContainer else MaterialTheme.colorScheme.onSurfaceVariant)
                                }
                            }
                            if (checked) Row(
                                modifier = Modifier.fillMaxWidth().padding(start = IDrugSpacing.md, end = IDrugSpacing.xs),
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text(stringResource(R.string.failover_priority, index + 1),
                                    style = MaterialTheme.typography.labelLarge, modifier = Modifier.weight(1f))
                                IconButton(enabled = index > 0, onClick = {
                                    onReserves(selected.toMutableList().apply { add(index - 1, removeAt(index)) })
                                }) {
                                    Icon(Icons.Rounded.ArrowUpward, stringResource(R.string.failover_move_up))
                                }
                                IconButton(enabled = index < selected.lastIndex, onClick = {
                                    onReserves(selected.toMutableList().apply { add(index + 1, removeAt(index)) })
                                }) {
                                    Icon(Icons.Rounded.ArrowDownward, stringResource(R.string.failover_move_down))
                                }
                            }
                        }
                    }
                }
            }
            FilledTonalButton(
                onClick = closeSheet,
                modifier = Modifier.align(Alignment.End).padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.sm)
            ) { Text(stringResource(R.string.failover_done)) }
        }
    }
}
