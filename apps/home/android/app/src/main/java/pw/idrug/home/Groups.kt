@file:OptIn(androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class)
package pw.idrug.home

import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics

@Composable
internal fun SettingsSection(
    title: String,
    content: @Composable () -> Unit
) {
    Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)) {
        SettingsSectionHeading(title)
        Column(Modifier.fillMaxWidth()) { content() }
    }
}

@Composable
private fun SettingsSectionHeading(title: String) {
    Text(
        text = title,
        style = MaterialTheme.typography.titleMediumEmphasized,
        color = MaterialTheme.colorScheme.primary,
        modifier = Modifier.padding(start = IDrugSpacing.xs).semantics { heading() }
    )
}

@Composable
internal fun GroupDivider() {
    Spacer(Modifier.height(ListItemDefaults.SegmentedGap))
}
