@file:OptIn(androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class)

package pw.idrug.connections.home

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.clickable
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.BugReport
import androidx.compose.material.icons.rounded.ChevronRight
import androidx.compose.material.icons.rounded.Info
import androidx.compose.material.icons.rounded.Notifications
import androidx.compose.material.icons.rounded.Sync
import androidx.compose.material.icons.rounded.Tune
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.Icon
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.ListItemDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.Dp
import pw.idrug.connections.R
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.ui.theme.IDrugSize
import pw.idrug.connections.ui.theme.IDrugSpacing
import pw.idrug.connections.vpn.logging.IDrugDiagnostics
import pw.idrug.connections.connection.SubscriptionHwidMode

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun SettingsScreen(
    settings: ConnectionSettingsUi,
    locations: List<ConnectionLocationUi>,
    onFailoverReserves: (List<String>) -> Unit,
    notificationsGranted: Boolean,
    onRequestNotifications: (String?) -> Unit,
    onBooleanSetting: (String, Boolean) -> Unit,
    onSubscriptionHwidMode: (SubscriptionHwidMode) -> Unit,
    maintenanceOperation: MaintenanceOperation?,
    onCollectDiagnostics: () -> Unit,
    onSubscriptionRefreshHours: (Int) -> Unit,
    bottomContentPadding: Dp,
    onAbout: () -> Unit
) {
    BoxWithConstraints(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
        val horizontalPadding = if (maxWidth >= 600.dp) IDrugSpacing.lg else IDrugSpacing.md
        LazyColumn(
            modifier = Modifier.widthIn(max = IDrugSize.contentMaxWidth).fillMaxSize(),
            contentPadding = PaddingValues(
                start = horizontalPadding,
                top = IDrugSpacing.sm,
                end = horizontalPadding,
                bottom = IDrugSpacing.xl + bottomContentPadding
            ),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.lg)
        ) {
            item {
                FailoverSettingsSection(settings, locations, onBooleanSetting, onFailoverReserves)
            }
            item {
                SettingsSection(title = stringResource(R.string.settings_core_title)) {
                    SettingsSegment(0, 2) {
                        VersionRow("Xray", pw.idrug.connections.BuildConfig.XRAY_CORE_VERSION)
                    }
                    GroupDivider()
                    SettingsSegment(1, 2) {
                        VersionRow("AmneziaWG", pw.idrug.connections.BuildConfig.AMNEZIA_CORE_VERSION)
                    }
                }
            }
            item {
                SettingsSection(title = stringResource(R.string.settings_subscriptions_title)) {
                    SettingsSegment(0, 7) {
                    SettingSwitchRow(
                        icon = Icons.Rounded.Sync,
                        title = stringResource(R.string.settings_subscription_auto_update),
                        support = stringResource(R.string.settings_subscription_auto_update_support),
                        checked = settings.autoUpdateSubscriptions,
                        onChecked = { onBooleanSetting("autoUpdateSubscriptions", it) }
                    )
                    }
                    GroupDivider()
                    SubscriptionBatterySettings(settings, onSubscriptionRefreshHours, onBooleanSetting,
                        startIndex = 1, segmentCount = 7)
                    GroupDivider()
                    SettingsSegment(3, 7) {
                    PreferenceIntro(
                        icon = Icons.Rounded.Tune,
                        text = stringResource(R.string.settings_subscription_hwid_support)
                    )
                    }
                    GroupDivider()
                    Column(Modifier.selectableGroup()) {
                        SubscriptionHwidMode.entries.forEachIndexed { index, mode ->
                            SettingsSegment(index + 4, 7) {
                            SingleChoiceRow(
                                selected = settings.subscriptionHwidMode == mode,
                                title = stringResource(mode.titleResource),
                                support = stringResource(mode.supportResource),
                                onClick = { onSubscriptionHwidMode(mode) }
                            )
                            }
                            if (index != SubscriptionHwidMode.entries.lastIndex) {
                                GroupDivider(inset = true)
                            }
                        }
                    }
                }
            }

            item {
                Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)) {
                    Text(
                        text = stringResource(R.string.settings_notifications_title),
                        style = MaterialTheme.typography.titleSmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier
                            .padding(start = IDrugSpacing.xs)
                            .semantics { heading() }
                    )
                    if (!notificationsGranted) {
                        NotificationPermissionNotice {
                            onRequestNotifications(null)
                        }
                    }
                    SettingsGroup {
                        SettingsSegment(0, 3) {
                        SettingSwitchRow(
                            icon = Icons.Rounded.Notifications,
                            title = stringResource(R.string.settings_push),
                            support = stringResource(R.string.settings_push_support),
                            checked = settings.pushNotifications && notificationsGranted,
                            onChecked = { enabled ->
                                if (enabled && !notificationsGranted) {
                                    onRequestNotifications("pushNotifications")
                                } else {
                                    onBooleanSetting("pushNotifications", enabled)
                                }
                            }
                        )
                        }
                        GroupDivider()
                        SettingsSegment(1, 3) {
                        SettingSwitchRow(
                            icon = Icons.Rounded.Tune,
                            title = stringResource(R.string.settings_detailed_notification),
                            support = stringResource(R.string.settings_detailed_notification_support),
                            checked = settings.detailedNotification,
                            onChecked = { onBooleanSetting("detailedNotification", it) }
                        )
                        }
                        GroupDivider()
                        SettingsSegment(2, 3) {
                        SettingSwitchRow(
                            icon = Icons.Rounded.AutoAwesome,
                            title = stringResource(R.string.settings_live_updates),
                            support = stringResource(R.string.settings_live_updates_support),
                            checked = settings.liveUsageChip,
                            onChecked = { enabled ->
                                if (enabled && !notificationsGranted) {
                                    onRequestNotifications("liveUsageChip")
                                } else {
                                    onBooleanSetting("liveUsageChip", enabled)
                                }
                            }
                        )
                        }
                    }
                }
            }

            item {
                SettingsSection(title = stringResource(R.string.settings_support_title)) {
                    SettingsSegment(0, 2) {
                    SettingSwitchRow(
                        icon = Icons.Rounded.BugReport,
                        title = stringResource(R.string.settings_diagnostic_logging),
                        support = stringResource(R.string.settings_diagnostic_logging_support),
                        checked = settings.diagnosticLoggingEnabled,
                        onChecked = { onBooleanSetting(IDrugDiagnostics.PREFERENCE_KEY, it) }
                    )
                    }
                    GroupDivider()
                    SettingsSegment(1, 2) {
                    SettingActionRow(
                        icon = Icons.Rounded.BugReport,
                        title = stringResource(R.string.settings_diagnostics),
                        support = if (maintenanceOperation == MaintenanceOperation.DIAGNOSTICS) {
                            stringResource(R.string.settings_diagnostics_working)
                        } else {
                            stringResource(R.string.settings_diagnostics_support)
                        },
                        busy = maintenanceOperation == MaintenanceOperation.DIAGNOSTICS,
                        enabled = maintenanceOperation == null,
                        onClick = onCollectDiagnostics
                    )
                    }
                }
            }
            item {
                SettingsGroup {
                    SettingsSegment(0, 1) {
                    SettingActionRow(
                        icon = Icons.Rounded.Info,
                        title = stringResource(R.string.about_title),
                        support = stringResource(R.string.about_summary),
                        onClick = onAbout
                    )
                    }
                }
            }
            item { Spacer(Modifier.height(IDrugSpacing.xs)) }
        }
    }
}

private val SubscriptionHwidMode.titleResource: Int
    get() = when (this) {
        SubscriptionHwidMode.DISABLED -> R.string.settings_subscription_hwid_disabled
        SubscriptionHwidMode.DEVICE -> R.string.settings_subscription_hwid_device
        SubscriptionHwidMode.RANDOM -> R.string.settings_subscription_hwid_random
    }

private val SubscriptionHwidMode.supportResource: Int
    get() = when (this) {
        SubscriptionHwidMode.DISABLED -> R.string.settings_subscription_hwid_disabled_support
        SubscriptionHwidMode.DEVICE -> R.string.settings_subscription_hwid_device_support
        SubscriptionHwidMode.RANDOM -> R.string.settings_subscription_hwid_random_support
    }

enum class MaintenanceOperation {
    DIAGNOSTICS, UPDATE_CHECK, UPDATE_DOWNLOAD
}

@Composable
internal fun SettingsSection(
    title: String,
    content: @Composable () -> Unit
) {
    Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)) {
        Text(
            text = title,
            style = MaterialTheme.typography.titleMedium,
            color = MaterialTheme.colorScheme.primary,
            modifier = Modifier
                .padding(start = IDrugSpacing.xs)
                .semantics { heading() }
        )
        SettingsGroup(content)
    }
}

@Composable
private fun SettingsGroup(content: @Composable () -> Unit) {
    // The screen surface remains visible in the narrow gaps between individual segments.
    Column(Modifier.fillMaxWidth()) { content() }
}

@Composable
internal fun SettingSwitchRow(
    icon: ImageVector,
    title: String,
    support: String,
    checked: Boolean,
    onChecked: (Boolean) -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .defaultMinSize(minHeight = IDrugSize.touchTarget)
            .toggleable(
                value = checked,
                role = Role.Switch,
                onValueChange = onChecked
            )
            .padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.sm),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = MaterialTheme.colorScheme.primary,
            modifier = Modifier.size(24.dp)
        )
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
        ) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            Text(
                support,
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
        }
        Switch(checked = checked, onCheckedChange = null)
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
internal fun SettingActionRow(
    icon: ImageVector,
    title: String,
    support: String,
    busy: Boolean = false,
    enabled: Boolean = true,
    onClick: () -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .defaultMinSize(minHeight = IDrugSize.touchTarget)
            .clickable(enabled = enabled, role = Role.Button, onClick = onClick)
            .padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.sm),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = MaterialTheme.colorScheme.primary,
            modifier = Modifier.size(24.dp)
        )
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
        ) {
            Text(
                text = title,
                style = MaterialTheme.typography.titleMedium,
                color = if (enabled || busy) {
                    MaterialTheme.colorScheme.onSurface
                } else {
                    MaterialTheme.colorScheme.onSurface.copy(alpha = 0.38f)
                }
            )
            Text(
                text = support,
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
        }
        if (busy) {
            LoadingIndicator(modifier = Modifier.size(24.dp))
        } else {
            Icon(
                imageVector = Icons.Rounded.ChevronRight,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant
            )
        }
    }
}

@Composable
private fun PreferenceIntro(
    icon: ImageVector,
    text: String,
    contentPadding: PaddingValues = PaddingValues(IDrugSpacing.md)
) {
    Row(
        modifier = Modifier.fillMaxWidth().padding(contentPadding),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = MaterialTheme.colorScheme.primary,
            modifier = Modifier.size(24.dp)
        )
        Text(
            text = text,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.weight(1f)
        )
    }
}

@Composable
private fun SingleChoiceRow(
    selected: Boolean,
    title: String,
    support: String,
    onClick: () -> Unit
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .selectable(selected = selected, role = Role.RadioButton, onClick = onClick)
            .padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.sm),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
    ) {
        RadioButton(selected = selected, onClick = null)
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
        ) {
            Text(
                title,
                style = MaterialTheme.typography.titleMedium,
                color = if (selected) {
                    MaterialTheme.colorScheme.primary
                } else {
                    MaterialTheme.colorScheme.onSurface
                }
            )
            Text(
                support,
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
        }
    }
}

@Composable
internal fun GroupDivider(inset: Boolean = false) {
    Spacer(Modifier.height(ListItemDefaults.SegmentedGap))
}

@Composable
private fun NotificationPermissionNotice(onRequest: () -> Unit) {
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.extraLarge,
        color = MaterialTheme.colorScheme.tertiaryContainer,
        contentColor = MaterialTheme.colorScheme.onTertiaryContainer
    ) {
        Column(
            modifier = Modifier.padding(IDrugSpacing.md),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
            ) {
                Icon(Icons.Rounded.Notifications, contentDescription = null)
                Text(
                    stringResource(R.string.settings_notifications_permission),
                    style = MaterialTheme.typography.titleMedium
                )
            }
            Text(
                stringResource(R.string.settings_notifications_permission_support),
                style = MaterialTheme.typography.bodyMedium
            )
            FilledTonalButton(onClick = onRequest) {
                Text(stringResource(R.string.settings_notifications_allow))
            }
        }
    }
}
