package pw.idrug.connections.home

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.DeleteOutline
import androidx.compose.material.icons.rounded.Description
import androidx.compose.material.icons.rounded.Email
import androidx.compose.material.icons.rounded.Language
import androidx.compose.material.icons.rounded.PrivacyTip
import androidx.compose.material.icons.rounded.Shield
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.R
import pw.idrug.connections.play.PLAY_DELETE_URL
import pw.idrug.connections.play.PLAY_PRIVACY_URL
import pw.idrug.connections.play.PlayDisclosureDialog
import pw.idrug.connections.ui.theme.IDrugSize
import pw.idrug.connections.ui.theme.IDrugSpacing

/** Read-only product information. The root owns navigation, app bar and snackbar. */
@Composable
internal fun AboutScreen() {
    val context = LocalContext.current
    val uriHandler = LocalUriHandler.current
    val openLink: (String) -> Unit = { url ->
        runCatching { uriHandler.openUri(url) }
            .onFailure { (context as? HomeActivity)?.onPlayLinkUnavailable() }
    }
    // One transient surface at a time; deletion still requires explicit confirmation.
    var disclosure by rememberSaveable { mutableStateOf<String?>(null) }
    if (disclosure != null) {
        val deletion = disclosure == "deletion"
        PlayDisclosureDialog(
            title = if (deletion) R.string.play_delete_account else R.string.play_vpn_title,
            body = if (deletion) R.string.play_delete_body else R.string.play_vpn_body,
            confirmLabel = if (deletion) R.string.play_delete_open else R.string.play_close,
            onConfirm = {
                if (deletion) openLink(PLAY_DELETE_URL)
                disclosure = null
            },
            onDismiss = { disclosure = null }
        )
    }
    BoxWithConstraints(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
        val horizontalPadding = if (maxWidth >= 600.dp) IDrugSpacing.lg else IDrugSpacing.md
        LazyColumn(
            modifier = Modifier.widthIn(max = IDrugSize.contentMaxWidth).fillMaxSize(),
            contentPadding = PaddingValues(
                start = horizontalPadding, end = horizontalPadding,
                top = IDrugSpacing.sm, bottom = IDrugSpacing.xl
            ),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.lg)
        ) {
            item(key = "versions") {
                SettingsSection(stringResource(R.string.about_versions)) {
                    SettingsSegment(0, 3) {
                        VersionRow("iDrug Connections", "${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})")
                    }
                    GroupDivider()
                    SettingsSegment(1, 3) { VersionRow("Xray", BuildConfig.XRAY_CORE_VERSION) }
                    GroupDivider()
                    SettingsSegment(2, 3) { VersionRow("AmneziaWG", BuildConfig.AMNEZIA_CORE_VERSION) }
                }
            }
            item(key = "privacy") {
                SettingsSection(stringResource(R.string.play_privacy_title)) {
                    SettingsSegment(0, 4) {
                    SettingActionRow(
                        Icons.Rounded.PrivacyTip,
                        stringResource(R.string.play_privacy_policy),
                        stringResource(R.string.play_privacy_support),
                        onClick = { openLink(PLAY_PRIVACY_URL) }
                    )
                    }
                    GroupDivider()
                    SettingsSegment(1, 4) {
                    SettingActionRow(
                        Icons.Rounded.Description,
                        stringResource(R.string.about_terms), "idrug.pw/terms",
                        onClick = { openLink("https://idrug.pw/terms") }
                    )
                    }
                    GroupDivider()
                    SettingsSegment(2, 4) {
                    SettingActionRow(
                        Icons.Rounded.Shield,
                        stringResource(R.string.play_vpn_title),
                        stringResource(R.string.about_vpn_support),
                        onClick = { disclosure = "vpn" }
                    )
                    }
                    GroupDivider()
                    SettingsSegment(3, 4) {
                    SettingActionRow(
                        Icons.Rounded.DeleteOutline,
                        stringResource(R.string.play_delete_account),
                        stringResource(R.string.play_delete_support),
                        onClick = { disclosure = "deletion" }
                    )
                    }
                }
            }
            item(key = "contacts") {
                SettingsSection(stringResource(R.string.about_contacts)) {
                    SettingsSegment(0, 3) { VersionRow(stringResource(R.string.about_developer), "iDrug LLC") }
                    GroupDivider()
                    SettingsSegment(1, 3) {
                    SettingActionRow(
                        Icons.Rounded.Language,
                        stringResource(R.string.about_website), "idrug.pw",
                        onClick = { openLink("https://idrug.pw/") }
                    )
                    }
                    GroupDivider()
                    SettingsSegment(2, 3) {
                    SettingActionRow(
                        Icons.Rounded.Email,
                        stringResource(R.string.about_support), "idrugllc@gmail.com",
                        onClick = { openLink("mailto:idrugllc@gmail.com") }
                    )
                    }
                }
            }
        }
    }
}

@Composable
internal fun VersionRow(title: String, value: String) {
    Column(
        Modifier.fillMaxWidth().padding(IDrugSpacing.md),
        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
    ) {
        Text(title, style = MaterialTheme.typography.titleMedium)
        Text(value, style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}
