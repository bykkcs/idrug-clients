@file:OptIn(androidx.compose.material3.ExperimentalMaterial3Api::class)

package pw.idrug.connections.home

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material3.BottomSheetDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import pw.idrug.connections.R
import pw.idrug.connections.ui.theme.IDrugSpacing

/**
 * Shared profile modal shell.
 *
 * Devices, family, referrals and support intentionally use the same drag handle, header,
 * dismiss behavior and safe-area handling. Support fills available height, with a weighted
 * conversation and bottom composer. Data-driven sheets can opt into a stable height so loading
 * results do not move their top edge.
 */
@Composable
internal fun ProfileSheetScaffold(
    title: String,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier,
    subtitle: String? = null,
    icon: ImageVector? = null,
    fullHeight: Boolean = false,
    stableHeight: Boolean = false,
    interceptDismiss: ((() -> Unit) -> Unit)? = null,
    navigationIcon: (@Composable () -> Unit)? = null,
    actions: @Composable () -> Unit = {},
    content: @Composable ColumnScope.() -> Unit,
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val scope = rememberCoroutineScope()
    val currentOnDismiss by rememberUpdatedState(onDismiss)
    val currentInterceptDismiss by rememberUpdatedState(interceptDismiss)
    var closing by remember { mutableStateOf(false) }
    val maxSheetHeight = LocalConfiguration.current.screenHeightDp.dp * 0.88f
    val closeWithAnimation: () -> Unit = {
        if (!closing) {
            closing = true
            scope.launch {
                sheetState.hide()
                if (!sheetState.isVisible) currentOnDismiss() else closing = false
            }
        }
    }
    val requestDismiss: () -> Unit = {
        val interceptor = currentInterceptDismiss
        if (interceptor == null) closeWithAnimation() else interceptor(closeWithAnimation)
    }

    ModalBottomSheet(
        onDismissRequest = requestDismiss,
        sheetState = sheetState,
        dragHandle = { BottomSheetDefaults.DragHandle() },
        // A fixed-height sheet must not be remeasured as Material's top inset changes
        // with its drag offset. The content already applies its navigation-bar padding.
        contentWindowInsets = {
            if (stableHeight) WindowInsets(0, 0, 0, 0)
            else BottomSheetDefaults.modalWindowInsets
        },
        containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
        contentColor = MaterialTheme.colorScheme.onSurface,
    ) {
        Column(
            modifier = modifier
                .fillMaxWidth()
                .then(when {
                    fullHeight -> Modifier.imePadding().fillMaxHeight()
                    stableHeight -> Modifier.height(maxSheetHeight)
                    else -> Modifier.heightIn(max = maxSheetHeight)
                })
                .navigationBarsPadding(),
        ) {
            ProfileSheetHeader(
                title = title,
                subtitle = subtitle,
                icon = icon,
                onDismiss = requestDismiss,
                navigationIcon = navigationIcon,
                actions = actions,
            )
            content()
        }
    }
}

@Composable
private fun ProfileSheetHeader(
    title: String,
    subtitle: String?,
    icon: ImageVector?,
    onDismiss: () -> Unit,
    navigationIcon: (@Composable () -> Unit)?,
    actions: @Composable () -> Unit,
) {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = IDrugSpacing.lg, end = IDrugSpacing.xs, bottom = IDrugSpacing.sm),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
    ) {
        if (navigationIcon != null) {
            navigationIcon()
        } else if (icon != null) {
            Surface(
                modifier = Modifier.size(44.dp),
                shape = MaterialTheme.shapes.large,
                color = MaterialTheme.colorScheme.primaryContainer,
                contentColor = MaterialTheme.colorScheme.onPrimaryContainer,
            ) {
                Box(contentAlignment = Alignment.Center) {
                    Icon(icon, contentDescription = null)
                }
            }
        }

        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = title,
                style = MaterialTheme.typography.titleLarge,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            if (!subtitle.isNullOrBlank()) {
                Text(
                    text = subtitle,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }

        actions()
        IconButton(onClick = onDismiss) {
            Icon(Icons.Rounded.Close, contentDescription = stringResource(R.string.cancel))
        }
    }
}
