package pw.idrug.connections.home

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Devices
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import pw.idrug.connections.R
import pw.idrug.connections.ui.theme.IDrugSize
import pw.idrug.connections.ui.theme.IDrugSpacing

@Composable
internal fun AccountSubscriptionActionCard(
    action: AccountSubscriptionActionUi,
    actionLabel: String,
    onAction: () -> Unit,
    modifier: Modifier = Modifier
) {
    Surface(
        modifier = modifier
            .fillMaxWidth()
            .semantics { liveRegion = LiveRegionMode.Polite },
        shape = MaterialTheme.shapes.extraLarge,
        color = MaterialTheme.colorScheme.errorContainer,
        contentColor = MaterialTheme.colorScheme.onErrorContainer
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
                    shape = MaterialTheme.shapes.large,
                    color = MaterialTheme.colorScheme.onErrorContainer.copy(alpha = 0.10f),
                    contentColor = MaterialTheme.colorScheme.onErrorContainer
                ) {
                    Icon(
                        imageVector = Icons.Rounded.Devices,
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
                        text = stringResource(action.reason.titleResource()),
                        modifier = Modifier.semantics { heading() },
                        style = MaterialTheme.typography.titleMedium
                    )
                    Text(
                        text = stringResource(action.reason.supportResource()),
                        style = MaterialTheme.typography.bodyMedium
                    )
                }
            }

            if (action.limit != null && action.used != null) {
                Text(
                    text = stringResource(
                        R.string.account_subscription_device_usage,
                        action.used,
                        action.limit
                    ),
                    style = MaterialTheme.typography.labelLarge
                )
            }
            if (action.retainedConfigurationCount > 0) {
                Text(
                    text = pluralStringResource(
                        R.plurals.account_subscription_retained_connections,
                        action.retainedConfigurationCount,
                        action.retainedConfigurationCount
                    ),
                    style = MaterialTheme.typography.bodySmall
                )
            }

            FilledTonalButton(
                onClick = onAction,
                modifier = Modifier
                    .align(Alignment.End)
                    .heightIn(min = IDrugSize.touchTarget),
                colors = ButtonDefaults.filledTonalButtonColors(
                    containerColor = MaterialTheme.colorScheme.onErrorContainer,
                    contentColor = MaterialTheme.colorScheme.errorContainer
                )
            ) {
                Icon(
                    imageVector = Icons.Rounded.Devices,
                    contentDescription = null,
                    modifier = Modifier.size(IDrugSpacing.md)
                )
                Spacer(Modifier.width(IDrugSpacing.xs))
                Text(
                    text = actionLabel,
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis
                )
            }
        }
    }
}

private fun AccountSubscriptionActionReason.titleResource(): Int = when (this) {
    AccountSubscriptionActionReason.DEVICE_LIMIT ->
        R.string.account_subscription_device_limit_title
    AccountSubscriptionActionReason.DEVICE_ID_REQUIRED ->
        R.string.account_subscription_hwid_required_title
    AccountSubscriptionActionReason.DEVICE_UNLINKED ->
        R.string.account_subscription_device_unlinked_title
}

private fun AccountSubscriptionActionReason.supportResource(): Int = when (this) {
    AccountSubscriptionActionReason.DEVICE_LIMIT ->
        R.string.account_subscription_device_limit_support
    AccountSubscriptionActionReason.DEVICE_ID_REQUIRED ->
        R.string.account_subscription_hwid_required_support
    AccountSubscriptionActionReason.DEVICE_UNLINKED ->
        R.string.account_subscription_device_unlinked_support
}
