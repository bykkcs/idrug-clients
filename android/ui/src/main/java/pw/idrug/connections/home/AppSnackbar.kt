package pw.idrug.connections.home

import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.material3.Snackbar
import androidx.compose.material3.SnackbarData
import androidx.compose.material3.SnackbarDuration
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.SnackbarVisuals
import androidx.compose.material3.SwipeToDismissBox
import androidx.compose.material3.SwipeToDismissBoxValue
import androidx.compose.material3.rememberSwipeToDismissBoxState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.key
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import pw.idrug.connections.ui.theme.IDrugSpacing

enum class AppMessageTone {
    INFO,
    SUCCESS,
    WARNING,
    ERROR
}

data class AppMessage(
    val text: String,
    val tone: AppMessageTone
)

private data class AppSnackbarVisuals(
    override val message: String,
    val tone: AppMessageTone,
    override val actionLabel: String? = null,
    override val withDismissAction: Boolean = false,
    override val duration: SnackbarDuration = when (tone) {
        AppMessageTone.ERROR, AppMessageTone.WARNING -> SnackbarDuration.Long
        AppMessageTone.INFO, AppMessageTone.SUCCESS -> SnackbarDuration.Short
    }
) : SnackbarVisuals

suspend fun SnackbarHostState.showAppMessage(message: AppMessage) {
    showSnackbar(
        AppSnackbarVisuals(
            message = message.text,
            tone = message.tone
        )
    )
}

@Composable
fun IDrugSnackbarHost(
    hostState: SnackbarHostState,
    modifier: Modifier = Modifier
) {
    SnackbarHost(hostState = hostState, modifier = modifier) { data ->
        IDrugSnackbar(data)
    }
}

@Composable
private fun IDrugSnackbar(data: SnackbarData) {
    key(data.visuals) {
        val dismissState = rememberSwipeToDismissBoxState()
        val tone = (data.visuals as? AppSnackbarVisuals)?.tone ?: AppMessageTone.INFO
        val colors = appSnackbarColors(tone)
        SwipeToDismissBox(
            state = dismissState,
            backgroundContent = {},
            onDismiss = { value ->
                if (value != SwipeToDismissBoxValue.Settled) data.dismiss()
            }
        ) {
            Snackbar(
                snackbarData = data,
                containerColor = colors.container,
                contentColor = colors.content,
                modifier = Modifier
                    .widthIn(max = 560.dp)
                    .fillMaxWidth()
                    .padding(horizontal = IDrugSpacing.lg, vertical = IDrugSpacing.xs)
                    .semantics { liveRegion = LiveRegionMode.Polite },
            )
        }
    }
}

private data class AppSnackbarColors(
    val container: Color,
    val content: Color,
)

@Composable
private fun appSnackbarColors(tone: AppMessageTone): AppSnackbarColors = when (tone) {
    AppMessageTone.INFO -> AppSnackbarColors(
        container = androidx.compose.material3.MaterialTheme.colorScheme.inverseSurface,
        content = androidx.compose.material3.MaterialTheme.colorScheme.inverseOnSurface,
    )
    AppMessageTone.SUCCESS -> AppSnackbarColors(
        container = androidx.compose.material3.MaterialTheme.colorScheme.primaryContainer,
        content = androidx.compose.material3.MaterialTheme.colorScheme.onPrimaryContainer,
    )
    AppMessageTone.WARNING -> AppSnackbarColors(
        container = androidx.compose.material3.MaterialTheme.colorScheme.tertiaryContainer,
        content = androidx.compose.material3.MaterialTheme.colorScheme.onTertiaryContainer,
    )
    AppMessageTone.ERROR -> AppSnackbarColors(
        container = androidx.compose.material3.MaterialTheme.colorScheme.errorContainer,
        content = androidx.compose.material3.MaterialTheme.colorScheme.onErrorContainer,
    )
}
