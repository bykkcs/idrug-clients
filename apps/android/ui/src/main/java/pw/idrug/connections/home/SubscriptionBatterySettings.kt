package pw.idrug.connections.home

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.BatterySaver
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.ExpandMore
import androidx.compose.material.icons.rounded.Schedule
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import pw.idrug.connections.R
import pw.idrug.connections.connection.SubscriptionRefreshPolicy
import pw.idrug.connections.ui.theme.IDrugSize
import pw.idrug.connections.ui.theme.IDrugSpacing

@Composable
internal fun SubscriptionBatterySettings(
    settings: ConnectionSettingsUi,
    onRefreshHours: (Int) -> Unit,
    onBoolean: (String, Boolean) -> Unit,
    startIndex: Int = 0,
    segmentCount: Int = 2
) {
    var expanded by rememberSaveable { mutableStateOf(false) }
    // Only expansion is local UI state; the selection remains persisted by the ViewModel.
    SettingsSegment(startIndex, segmentCount) {
    Box {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .defaultMinSize(minHeight = IDrugSize.touchTarget)
                .clickable(role = Role.Button) { expanded = true }
                .padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.sm),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
        ) {
            Icon(Icons.Rounded.Schedule, contentDescription = null, tint = MaterialTheme.colorScheme.primary)
            Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)) {
                Text(stringResource(R.string.subscription_interval_title), style = MaterialTheme.typography.titleMedium)
                Text(
                    pluralStringResource(R.plurals.subscription_interval_hours,
                        settings.subscriptionRefreshHours, settings.subscriptionRefreshHours),
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.primary
                )
                Text(stringResource(R.string.subscription_interval_support),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            Icon(Icons.Rounded.ExpandMore, contentDescription = null)
        }
        DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            SubscriptionRefreshPolicy.intervals.forEach { hours ->
                val isSelected = settings.subscriptionRefreshHours == hours
                DropdownMenuItem(
                    text = { Text(pluralStringResource(R.plurals.subscription_interval_hours, hours, hours)) },
                    trailingIcon = {
                        if (isSelected) Icon(Icons.Rounded.Check, contentDescription = null)
                    },
                    modifier = Modifier
                        .defaultMinSize(minHeight = IDrugSize.touchTarget)
                        .semantics { selected = isSelected },
                    onClick = {
                        expanded = false
                        if (!isSelected) onRefreshHours(hours)
                    }
                )
            }
        }
    }
    }
    GroupDivider()
    SettingsSegment(startIndex + 1, segmentCount) {
    SettingSwitchRow(
        Icons.Rounded.BatterySaver,
        stringResource(R.string.subscription_low_battery),
        stringResource(R.string.subscription_low_battery_support),
        settings.deferSubscriptionsOnLowBattery,
        { onBoolean(SubscriptionRefreshPolicy.LOW_BATTERY_KEY, it) }
    )
    }
}
