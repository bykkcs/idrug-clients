package pw.idrug.connections.ota

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import pw.idrug.connections.R
import pw.idrug.connections.ui.theme.IDrugSpacing

@Composable
fun UpdateAvailableDialog(
    metadata: OtaMetadata,
    onInstall: () -> Unit,
    onDismiss: () -> Unit
) {
    val changelog = metadata.localizedChangelog().trim()
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.update_available_title)) },
        text = {
            Column(
                modifier = Modifier.heightIn(max = 320.dp).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
            ) {
                Text(stringResource(R.string.update_available_version, metadata.versionName))
                if (changelog.isNotEmpty()) {
                    Text(changelog)
                }
                Text(stringResource(R.string.update_available_support))
            }
        },
        confirmButton = {
            TextButton(onClick = onInstall) {
                Text(stringResource(R.string.update_install))
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(stringResource(R.string.cancel))
            }
        }
    )
}
