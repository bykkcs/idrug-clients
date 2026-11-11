package pw.idrug.connections.play

import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import pw.idrug.connections.R

const val PLAY_PRIVACY_URL = "https://idrug.pw/privacy"
const val PLAY_DELETE_URL = "https://idrug.pw/account-deletion"

@Composable
fun PlayDisclosureDialog(
    title: Int,
    body: Int,
    confirmLabel: Int,
    onConfirm: () -> Unit,
    onDismiss: () -> Unit
) {
    val uriHandler = LocalUriHandler.current
    val context = LocalContext.current
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(title)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                Text(stringResource(body))
                TextButton(onClick = {
                    runCatching { uriHandler.openUri(PLAY_PRIVACY_URL) }.onFailure {
                        (context as? pw.idrug.connections.home.HomeActivity)?.onPlayLinkUnavailable()
                    }
                }) {
                    Text(stringResource(R.string.play_privacy_policy))
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onConfirm) { Text(stringResource(confirmLabel)) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.play_cancel)) }
        }
    )
}
