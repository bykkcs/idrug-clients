package pw.idrug.connections.ui.components

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.sizeIn
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import pw.idrug.connections.ui.theme.IDrugSize
import pw.idrug.connections.ui.theme.IDrugSpacing

enum class IDrugStatusTone {
    Neutral,
    Accent,
    Success,
    Warning,
    Error,
}

fun Modifier.idrugMinimumTouchTarget(): Modifier = sizeIn(
    minWidth = IDrugSize.touchTarget,
    minHeight = IDrugSize.touchTarget,
)

@Composable
fun IDrugScreenContainer(
    modifier: Modifier = Modifier,
    maxWidth: Dp = IDrugSize.contentMaxWidth,
    contentPadding: PaddingValues = PaddingValues(horizontal = IDrugSpacing.md),
    content: @Composable BoxScope.() -> Unit,
) {
    Box(
        modifier = modifier.fillMaxWidth(),
        contentAlignment = Alignment.TopCenter,
    ) {
        Box(
            modifier = Modifier
                .widthIn(max = maxWidth)
                .fillMaxWidth()
                .padding(contentPadding),
            content = content,
        )
    }
}

@Composable
fun IDrugSectionHeading(
    title: String,
    modifier: Modifier = Modifier,
    supportingText: String? = null,
    actionLabel: String? = null,
    onAction: (() -> Unit)? = null,
) {
    Row(
        modifier = modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs),
        ) {
            Text(
                text = title,
                modifier = Modifier.semantics { heading() },
                style = MaterialTheme.typography.titleMedium,
                color = MaterialTheme.colorScheme.primary,
            )
            if (!supportingText.isNullOrBlank()) {
                Text(
                    text = supportingText,
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }

        if (actionLabel != null && onAction != null) {
            Spacer(modifier = Modifier.width(IDrugSpacing.xs))
            TextButton(
                onClick = onAction,
                modifier = Modifier.idrugMinimumTouchTarget(),
            ) {
                Text(text = actionLabel)
            }
        }
    }
}

@Composable
fun IDrugLeadingIconContainer(
    modifier: Modifier = Modifier,
    tone: IDrugStatusTone = IDrugStatusTone.Neutral,
    icon: @Composable () -> Unit,
) {
    val colors = statusColors(tone)
    Surface(
        modifier = modifier.size(40.dp),
        shape = MaterialTheme.shapes.small,
        color = colors.container,
        contentColor = colors.content,
    ) {
        Box(contentAlignment = Alignment.Center) {
            icon()
        }
    }
}

@Composable
fun IDrugGroupedSurface(
    modifier: Modifier = Modifier,
    contentPadding: PaddingValues = PaddingValues(IDrugSpacing.xs),
    content: @Composable ColumnScope.() -> Unit,
) {
    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.extraLarge,
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        contentColor = MaterialTheme.colorScheme.onSurface,
    ) {
        Column(
            modifier = Modifier.padding(contentPadding),
            content = content,
        )
    }
}

@Composable
fun IDrugEmptyState(
    title: String,
    modifier: Modifier = Modifier,
    description: String? = null,
    actionLabel: String? = null,
    onAction: (() -> Unit)? = null,
    icon: (@Composable () -> Unit)? = null,
) {
    IDrugMessageState(
        title = title,
        modifier = modifier,
        description = description,
        tone = IDrugStatusTone.Neutral,
        actionLabel = actionLabel,
        onAction = onAction,
        icon = icon,
    )
}

@Composable
fun IDrugErrorState(
    title: String,
    modifier: Modifier = Modifier,
    description: String? = null,
    actionLabel: String? = null,
    onAction: (() -> Unit)? = null,
    icon: (@Composable () -> Unit)? = null,
) {
    IDrugMessageState(
        title = title,
        modifier = modifier,
        description = description,
        tone = IDrugStatusTone.Error,
        actionLabel = actionLabel,
        onAction = onAction,
        icon = icon,
    )
}

@Composable
fun IDrugStatusPill(
    text: String,
    modifier: Modifier = Modifier,
    tone: IDrugStatusTone = IDrugStatusTone.Neutral,
    leadingIcon: (@Composable () -> Unit)? = null,
) {
    val colors = statusColors(tone)
    Surface(
        modifier = modifier.widthIn(max = 360.dp),
        shape = MaterialTheme.shapes.extraLarge,
        color = colors.container,
        contentColor = colors.content,
    ) {
        Row(
            modifier = Modifier
                .heightIn(min = IDrugSpacing.xl)
                .padding(horizontal = IDrugSpacing.sm, vertical = IDrugSpacing.xxs),
            horizontalArrangement = Arrangement.Center,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (leadingIcon != null) {
                leadingIcon()
                Spacer(modifier = Modifier.width(IDrugSpacing.xs))
            }
            Text(
                text = text,
                style = MaterialTheme.typography.labelMedium,
                maxLines = 2,
            )
        }
    }
}

@Composable
private fun IDrugMessageState(
    title: String,
    modifier: Modifier,
    description: String?,
    tone: IDrugStatusTone,
    actionLabel: String?,
    onAction: (() -> Unit)?,
    icon: (@Composable () -> Unit)?,
) {
    val isError = tone == IDrugStatusTone.Error
    val outerColors = if (isError) {
        StatusColors(
            container = MaterialTheme.colorScheme.errorContainer,
            content = MaterialTheme.colorScheme.onErrorContainer,
        )
    } else {
        StatusColors(
            container = MaterialTheme.colorScheme.surfaceContainerLow,
            content = MaterialTheme.colorScheme.onSurface,
        )
    }
    val accentColors = statusColors(tone)

    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.extraLarge,
        color = outerColors.container,
        contentColor = outerColors.content,
    ) {
        Column(
            modifier = Modifier.padding(
                horizontal = IDrugSpacing.lg,
                vertical = IDrugSpacing.xl,
            ),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
        ) {
            if (icon != null) {
                Surface(
                    modifier = Modifier.size(IDrugSize.touchTarget),
                    shape = MaterialTheme.shapes.medium,
                    color = accentColors.container,
                    contentColor = accentColors.content,
                ) {
                    Box(contentAlignment = Alignment.Center) {
                        icon()
                    }
                }
                Spacer(modifier = Modifier.size(IDrugSpacing.xxs))
            }

            Text(
                text = title,
                style = MaterialTheme.typography.titleMedium,
                textAlign = TextAlign.Center,
            )
            if (!description.isNullOrBlank()) {
                Text(
                    text = description,
                    style = MaterialTheme.typography.bodyMedium,
                    textAlign = TextAlign.Center,
                )
            }

            if (actionLabel != null && onAction != null) {
                Spacer(modifier = Modifier.size(IDrugSpacing.xxs))
                FilledTonalButton(
                    onClick = onAction,
                    modifier = Modifier
                        .heightIn(min = IDrugSize.touchTarget)
                        .widthIn(max = 280.dp),
                    colors = ButtonDefaults.filledTonalButtonColors(
                        containerColor = accentColors.container,
                        contentColor = accentColors.content,
                    ),
                ) {
                    Text(
                        text = actionLabel,
                        maxLines = 2,
                        textAlign = TextAlign.Center,
                    )
                }
            }
        }
    }
}

private data class StatusColors(
    val container: Color,
    val content: Color,
)

@Composable
private fun statusColors(tone: IDrugStatusTone): StatusColors = when (tone) {
    IDrugStatusTone.Neutral -> StatusColors(
        container = MaterialTheme.colorScheme.surfaceContainerHighest,
        content = MaterialTheme.colorScheme.onSurfaceVariant,
    )

    IDrugStatusTone.Accent -> StatusColors(
        container = MaterialTheme.colorScheme.primaryContainer,
        content = MaterialTheme.colorScheme.onPrimaryContainer,
    )

    IDrugStatusTone.Success -> StatusColors(
        container = MaterialTheme.colorScheme.secondaryContainer,
        content = MaterialTheme.colorScheme.onSecondaryContainer,
    )

    IDrugStatusTone.Warning -> StatusColors(
        container = MaterialTheme.colorScheme.tertiaryContainer,
        content = MaterialTheme.colorScheme.onTertiaryContainer,
    )

    IDrugStatusTone.Error -> StatusColors(
        container = MaterialTheme.colorScheme.error,
        content = MaterialTheme.colorScheme.onError,
    )
}
