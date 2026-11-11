@file:OptIn(
    androidx.compose.foundation.layout.ExperimentalLayoutApi::class,
    androidx.compose.material3.ExperimentalMaterial3Api::class
)

package pw.idrug.connections.home

import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowForward
import androidx.compose.material.icons.automirrored.rounded.FormatListBulleted
import androidx.compose.material.icons.automirrored.rounded.Rule
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.Code
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Delete
import androidx.compose.material.icons.rounded.Dns
import androidx.compose.material.icons.rounded.Edit
import androidx.compose.material.icons.rounded.ErrorOutline
import androidx.compose.material.icons.rounded.KeyboardArrowDown
import androidx.compose.material.icons.rounded.KeyboardArrowUp
import androidx.compose.material.icons.rounded.Schedule
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExposedDropdownMenuAnchorType
import androidx.compose.material3.ExposedDropdownMenuBox
import androidx.compose.material3.ExposedDropdownMenuDefaults
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.PrimaryTabRow
import androidx.compose.material3.RadioButton
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Tab
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import pw.idrug.connections.R
import pw.idrug.connections.connection.TrafficRuleAction
import pw.idrug.connections.connection.SystemTrafficRule
import pw.idrug.connections.connection.SystemTrafficRuleSettings
import pw.idrug.connections.connection.UserTrafficRule
import pw.idrug.connections.connection.UserTrafficRuleValidator
import pw.idrug.connections.connection.UserTrafficRulesTextCodec
import pw.idrug.connections.engine.data.model.DomainRuleType
import pw.idrug.connections.ui.theme.IDrugSize
import pw.idrug.connections.ui.theme.IDrugSpacing

@Composable
internal fun TrafficRulesEntryCard(
    rules: List<UserTrafficRule>,
    onOpen: () -> Unit,
    modifier: Modifier = Modifier
) {
    Surface(
        onClick = onOpen,
        modifier = modifier
            .fillMaxWidth()
            .defaultMinSize(minHeight = 64.dp),
        shape = MaterialTheme.shapes.extraLarge,
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        contentColor = MaterialTheme.colorScheme.onSurface
    ) {
        Row(
            modifier = Modifier.padding(
                horizontal = IDrugSpacing.md,
                vertical = IDrugSpacing.xs
            ),
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Icon(
                imageVector = Icons.AutoMirrored.Rounded.Rule,
                contentDescription = null,
                modifier = Modifier.size(24.dp),
                tint = MaterialTheme.colorScheme.primary
            )
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
            ) {
                Text(
                    text = stringResource(R.string.routing_rules_title),
                    style = MaterialTheme.typography.titleMedium
                )
                Text(
                    text = stringResource(
                        R.string.routing_rules_summary,
                        rules.count(UserTrafficRule::enabled)
                    ),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant
                )
            }
            Icon(
                imageVector = Icons.AutoMirrored.Rounded.ArrowForward,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSurfaceVariant
            )
        }
    }
}

private enum class TrafficRulesMode {
    LIST,
    TEXT
}

internal enum class TrafficRulesSection {
    BASICS,
    RULES
}

@Composable
internal fun TrafficRulesTabRow(
    section: TrafficRulesSection,
    onSectionChange: (TrafficRulesSection) -> Unit,
    modifier: Modifier = Modifier,
    containerColor: Color = MaterialTheme.colorScheme.surface
) {
    PrimaryTabRow(
        selectedTabIndex = section.ordinal,
        modifier = modifier.fillMaxWidth(),
        containerColor = containerColor
    ) {
        TrafficRulesSection.entries.forEach { option ->
            Tab(
                selected = section == option,
                onClick = { onSectionChange(option) },
                text = {
                    Text(
                        text = stringResource(
                            if (option == TrafficRulesSection.BASICS) {
                                R.string.routing_rules_basics_tab
                            } else {
                                R.string.routing_rules_custom_tab
                            }
                        ),
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis
                    )
                }
            )
        }
    }
}

@Composable
internal fun TrafficRulesScreen(
    rules: List<UserTrafficRule>,
    systemRules: SystemTrafficRuleSettings,
    dnsProvider: DnsProvider,
    runtimeApply: RuntimeApplyUiState,
    working: Boolean,
    error: String?,
    onUpsert: (UserTrafficRule) -> Unit,
    onToggle: (String, Boolean) -> Unit,
    onDelete: (String) -> Unit,
    onMove: (String, Int) -> Unit,
    onReplace: (List<UserTrafficRule>) -> Unit,
    onSystemRule: (SystemTrafficRule, Boolean) -> Unit,
    onDnsProvider: (DnsProvider) -> Unit,
    section: TrafficRulesSection,
    providerManagedDnsTransport: Boolean = false,
    modifier: Modifier = Modifier
) {
    var mode by rememberSaveable { mutableStateOf(TrafficRulesMode.LIST) }
    var editingRule by remember { mutableStateOf<UserTrafficRule?>(null) }
    var editorVisible by remember { mutableStateOf(false) }
    var deleteCandidate by remember { mutableStateOf<UserTrafficRule?>(null) }
    var rawText by remember(rules) {
        mutableStateOf(UserTrafficRulesTextCodec.encode(rules))
    }
    var rawError by remember { mutableStateOf<String?>(null) }
    val basicsListState = rememberLazyListState()
    val rulesListState = rememberLazyListState()

    BoxWithConstraints(modifier.fillMaxSize()) {
        val screenMargin = if (maxWidth >= 600.dp) IDrugSpacing.lg else IDrugSpacing.md
        Box(
            modifier = Modifier.fillMaxSize(),
            contentAlignment = Alignment.TopCenter
        ) {
            LazyColumn(
                state = if (section == TrafficRulesSection.BASICS) {
                    basicsListState
                } else {
                    rulesListState
                },
                modifier = Modifier
                    .widthIn(max = IDrugSize.contentMaxWidth)
                    .fillMaxSize(),
                contentPadding = PaddingValues(
                    start = screenMargin,
                    top = IDrugSpacing.md,
                    end = screenMargin,
                    bottom = IDrugSpacing.xxl
                ),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.md)
            ) {
                if (runtimeApply.phase != RuntimeApplyPhase.IDLE) {
                    item(key = "runtime-apply-status") {
                        RuntimeApplyStatusCard(runtimeApply)
                    }
                }

                if (!error.isNullOrBlank()) {
                    item(key = "rules-error") {
                        ErrorSurface(error)
                    }
                }

                if (section == TrafficRulesSection.BASICS) {
                    if (providerManagedDnsTransport) item(key = "provider-managed-settings") {
                        Text(
                            text = stringResource(R.string.routing_full_profile_settings),
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                    item(key = "dns-provider") {
                        DnsProviderCard(
                            selected = dnsProvider,
                            enabled = !working && !providerManagedDnsTransport,
                            onProvider = onDnsProvider
                        )
                    }

                    item(key = "system-rules") {
                        SystemTrafficRulesCard(
                            settings = systemRules,
                            enabled = !working,
                            onRule = onSystemRule
                        )
                    }

                    item(key = "transport-rules") {
                        TransportTrafficRulesCard(
                            settings = systemRules,
                            enabled = !working && !providerManagedDnsTransport,
                            onRule = onSystemRule
                        )
                    }
                } else {
                    item(key = "rules-mode") {
                        val options = TrafficRulesMode.entries
                        SingleChoiceSegmentedButtonRow(Modifier.fillMaxWidth()) {
                            options.forEachIndexed { index, option ->
                                SegmentedButton(
                                    selected = mode == option,
                                    onClick = {
                                        mode = option
                                        rawError = null
                                    },
                                    shape = SegmentedButtonDefaults.itemShape(
                                        index,
                                        options.size
                                    ),
                                    icon = {
                                        Icon(
                                            imageVector = if (
                                                option == TrafficRulesMode.LIST
                                            ) {
                                                Icons.AutoMirrored.Rounded.FormatListBulleted
                                            } else {
                                                Icons.Rounded.Code
                                            },
                                            contentDescription = null,
                                            modifier = Modifier.size(18.dp)
                                        )
                                    },
                                    label = {
                                        Text(
                                            stringResource(
                                                if (option == TrafficRulesMode.LIST) {
                                                    R.string.routing_rules_visual_mode
                                                } else {
                                                    R.string.routing_rules_text_mode
                                                }
                                            )
                                        )
                                    }
                                )
                            }
                        }
                    }

                    if (mode == TrafficRulesMode.LIST) {
                        item(key = "rules-add") {
                            Button(
                                onClick = {
                                    editingRule = null
                                    editorVisible = true
                                },
                                enabled = !working
                            ) {
                                Icon(Icons.Rounded.Add, contentDescription = null)
                                Spacer(Modifier.width(IDrugSpacing.xs))
                                Text(stringResource(R.string.routing_rule_add))
                            }
                        }

                        if (rules.isEmpty()) {
                            item(key = "rules-empty") {
                                Surface(
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .heightIn(min = 144.dp),
                                    shape = MaterialTheme.shapes.large,
                                    color = MaterialTheme.colorScheme.surfaceContainerLow,
                                    contentColor = MaterialTheme.colorScheme.onSurface
                                ) {
                                    Column(
                                        modifier = Modifier.padding(IDrugSpacing.lg),
                                        horizontalAlignment = Alignment.CenterHorizontally,
                                        verticalArrangement = Arrangement.Center
                                    ) {
                                        Text(
                                            text = stringResource(
                                                R.string.routing_rules_empty
                                            ),
                                            style = MaterialTheme.typography.titleMedium
                                        )
                                        Text(
                                            text = stringResource(
                                                R.string.routing_rules_empty_support
                                            ),
                                            style = MaterialTheme.typography.bodyMedium,
                                            color = MaterialTheme.colorScheme.onSurfaceVariant
                                        )
                                    }
                                }
                            }
                        } else {
                            itemsIndexed(
                                items = rules,
                                key = { _, rule -> rule.id }
                            ) { index, rule ->
                                TrafficRuleCard(
                                    rule = rule,
                                    enabled = !working,
                                    canMoveUp = index > 0,
                                    canMoveDown = index < rules.lastIndex,
                                    onToggle = { onToggle(rule.id, it) },
                                    onEdit = {
                                        editingRule = rule
                                        editorVisible = true
                                    },
                                    onDelete = { deleteCandidate = rule },
                                    onMove = { onMove(rule.id, it) }
                                )
                            }
                        }
                    } else {
                        item(key = "rules-text-support") {
                            Text(
                                text = stringResource(R.string.routing_rules_text_support),
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                        item(key = "rules-text-editor") {
                            OutlinedTextField(
                                value = rawText,
                                onValueChange = {
                                    rawText = it
                                    rawError = null
                                },
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .heightIn(min = 360.dp),
                                enabled = !working,
                                label = {
                                    Text(stringResource(R.string.routing_rules_text_label))
                                },
                                supportingText = {
                                    Text(
                                        rawError ?: stringResource(
                                            R.string.routing_rules_text_hint
                                        )
                                    )
                                },
                                isError = rawError != null,
                                textStyle = MaterialTheme.typography.bodyMedium.copy(
                                    fontFamily = FontFamily.Monospace
                                ),
                                minLines = 12
                            )
                        }
                        item(key = "rules-text-actions") {
                            FlowRow(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
                                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
                            ) {
                                TextButton(
                                    onClick = {
                                        rawText = UserTrafficRulesTextCodec.encode(rules)
                                        rawError = null
                                    },
                                    enabled = !working
                                ) {
                                    Text(
                                        stringResource(
                                            R.string.routing_rules_restore_text
                                        )
                                    )
                                }
                                Button(
                                    onClick = {
                                        runCatching {
                                            UserTrafficRulesTextCodec.decode(rawText, rules)
                                        }.onSuccess {
                                            rawError = null
                                            onReplace(it)
                                        }.onFailure {
                                            rawError = it.message ?: stringResourceFallback()
                                        }
                                    },
                                    enabled = !working
                                ) {
                                    Text(
                                        stringResource(
                                            R.string.routing_rules_apply_text
                                        )
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    if (editorVisible) {
        TrafficRuleEditorDialog(
            initial = editingRule,
            onDismiss = { editorVisible = false },
            onSave = {
                onUpsert(it)
                editorVisible = false
            }
        )
    }

    deleteCandidate?.let { rule ->
        AlertDialog(
            onDismissRequest = { deleteCandidate = null },
            title = { Text(stringResource(R.string.routing_rule_delete_title)) },
            text = { Text(stringResource(R.string.routing_rule_delete_support, rule.name)) },
            confirmButton = {
                TextButton(
                    onClick = {
                        onDelete(rule.id)
                        deleteCandidate = null
                    }
                ) {
                    Text(
                        text = stringResource(R.string.action_delete),
                        color = MaterialTheme.colorScheme.error
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { deleteCandidate = null }) {
                    Text(stringResource(R.string.action_cancel))
                }
            }
        )
    }
}

@Composable
internal fun RuntimeApplyStatusCard(
    state: RuntimeApplyUiState,
    modifier: Modifier = Modifier
) {
    val applying = state.phase == RuntimeApplyPhase.SAVING ||
        state.phase == RuntimeApplyPhase.APPLYING
    val failed = state.phase == RuntimeApplyPhase.FAILED
    val containerColor = when {
        failed -> MaterialTheme.colorScheme.errorContainer
        applying -> MaterialTheme.colorScheme.secondaryContainer
        else -> MaterialTheme.colorScheme.tertiaryContainer
    }
    val contentColor = when {
        failed -> MaterialTheme.colorScheme.onErrorContainer
        applying -> MaterialTheme.colorScheme.onSecondaryContainer
        else -> MaterialTheme.colorScheme.onTertiaryContainer
    }
    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = containerColor,
        contentColor = contentColor
    ) {
        Row(
            modifier = Modifier.padding(IDrugSpacing.md),
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.md),
            verticalAlignment = Alignment.CenterVertically
        ) {
            when {
                applying -> CircularProgressIndicator(
                    modifier = Modifier.size(24.dp),
                    strokeWidth = 3.dp,
                    color = contentColor
                )
                failed -> Icon(Icons.Rounded.ErrorOutline, contentDescription = null)
                state.phase == RuntimeApplyPhase.NEXT_CONNECTION ->
                    Icon(Icons.Rounded.Schedule, contentDescription = null)
                else -> Icon(Icons.Rounded.CheckCircle, contentDescription = null)
            }
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
            ) {
                Text(
                    text = stringResource(
                        R.string.runtime_apply_title,
                        stringResource(state.operationLabel)
                    ),
                    style = MaterialTheme.typography.titleSmall
                )
                Text(
                    text = stringResource(
                        when (state.phase) {
                            RuntimeApplyPhase.SAVING -> R.string.runtime_apply_saving
                            RuntimeApplyPhase.APPLYING -> R.string.runtime_apply_restarting
                            RuntimeApplyPhase.APPLIED -> R.string.runtime_apply_applied
                            RuntimeApplyPhase.NEXT_CONNECTION ->
                                R.string.runtime_apply_next_connection
                            RuntimeApplyPhase.FAILED -> R.string.runtime_apply_failed_detail
                            RuntimeApplyPhase.IDLE -> R.string.runtime_apply_applied
                        }
                    ),
                    style = MaterialTheme.typography.bodySmall
                )
            }
        }
    }
}

@Composable
private fun DnsProviderCard(
    selected: DnsProvider,
    enabled: Boolean,
    onProvider: (DnsProvider) -> Unit,
    modifier: Modifier = Modifier
) {
    Column(
        modifier = modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
    ) {
        Text(
            text = stringResource(R.string.settings_dns_provider),
            style = MaterialTheme.typography.titleMedium
        )
        Column(Modifier.fillMaxWidth()) {
            Column(Modifier.selectableGroup()) {
                SettingsSegment(0, DnsProvider.entries.size + 1) {
                Row(
                    modifier = Modifier.padding(IDrugSpacing.md),
                    horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.md),
                    verticalAlignment = Alignment.Top
                ) {
                    Icon(
                        Icons.Rounded.Dns,
                        contentDescription = null,
                        tint = MaterialTheme.colorScheme.primary
                    )
                    Text(
                        text = stringResource(R.string.traffic_dns_explanation),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant
                    )
                }
                }
                GroupDivider()
                DnsProvider.entries.forEachIndexed { index, provider ->
                    SettingsSegment(index + 1, DnsProvider.entries.size + 1) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = 64.dp)
                            .selectable(
                                selected = selected == provider,
                                enabled = enabled,
                                role = Role.RadioButton,
                                onClick = { onProvider(provider) }
                            )
                            .padding(horizontal = IDrugSpacing.md),
                        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.md),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        RadioButton(
                            selected = selected == provider,
                            onClick = null,
                            enabled = enabled
                        )
                        Column(Modifier.weight(1f)) {
                            Text(provider.title, style = MaterialTheme.typography.bodyLarge)
                            Text(
                                provider.servers.joinToString(" · "),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }
                    }
                    if (index < DnsProvider.entries.lastIndex) {
                        GroupDivider(inset = true)
                    }
                }
            }
        }
    }
}

@Composable
private fun SystemTrafficRulesCard(
    settings: SystemTrafficRuleSettings,
    enabled: Boolean,
    onRule: (SystemTrafficRule, Boolean) -> Unit,
    modifier: Modifier = Modifier
) {
    TrafficRuleSettingsCard(
        title = stringResource(R.string.routing_system_rules_title),
        rules = SYSTEM_TRAFFIC_RULES,
        settings = settings,
        enabled = enabled,
        onRule = onRule,
        modifier = modifier
    )
}

@Composable
private fun TransportTrafficRulesCard(
    settings: SystemTrafficRuleSettings,
    enabled: Boolean,
    onRule: (SystemTrafficRule, Boolean) -> Unit,
    modifier: Modifier = Modifier
) {
    TrafficRuleSettingsCard(
        title = stringResource(R.string.routing_transport_rules_title),
        rules = TRANSPORT_TRAFFIC_RULES,
        settings = settings,
        enabled = enabled,
        onRule = onRule,
        modifier = modifier
    )
}

@Composable
private fun TrafficRuleSettingsCard(
    title: String,
    rules: List<SystemTrafficRule>,
    settings: SystemTrafficRuleSettings,
    enabled: Boolean,
    onRule: (SystemTrafficRule, Boolean) -> Unit,
    modifier: Modifier = Modifier
) {
    Column(
        modifier = modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
    ) {
        Text(
            text = title,
            style = MaterialTheme.typography.titleMedium
        )
        Column(Modifier.fillMaxWidth()) {
            Column {
                rules.forEachIndexed { index, rule ->
                    val checked = settings.enabled(rule)
                    val ruleEnabled = enabled &&
                        (rule != SystemTrafficRule.XUDP || settings.muxEnabled)
                    SettingsSegment(index, rules.size) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(min = 64.dp)
                            .toggleable(
                                value = checked,
                                enabled = ruleEnabled,
                                role = Role.Switch,
                                onValueChange = { onRule(rule, it) }
                            )
                            .padding(
                                horizontal = IDrugSpacing.md,
                                vertical = IDrugSpacing.sm
                            ),
                        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.md),
                        verticalAlignment = Alignment.CenterVertically
                    ) {
                        Column(
                            modifier = Modifier.weight(1f),
                            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
                        ) {
                            Text(
                                text = stringResource(rule.titleResource()),
                                style = MaterialTheme.typography.bodyLarge
                            )
                            Text(
                                text = stringResource(rule.supportResource()),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                        Switch(
                            checked = checked,
                            onCheckedChange = null,
                            enabled = ruleEnabled
                        )
                    }
                    }
                    if (index < rules.lastIndex) {
                        GroupDivider(inset = true)
                    }
                }
            }
        }
    }
}

private fun SystemTrafficRule.titleResource(): Int = when (this) {
    SystemTrafficRule.TRAFFIC_SNIFFING -> R.string.routing_system_sniff
    SystemTrafficRule.DNS_HIJACK -> R.string.routing_system_dns
    SystemTrafficRule.ICMP_BYPASS -> R.string.routing_system_icmp
    SystemTrafficRule.BLOCK_QUIC -> R.string.routing_system_quic
    SystemTrafficRule.BLOCK_ADS -> R.string.routing_system_ads
    SystemTrafficRule.IPV6 -> R.string.settings_ipv6
    SystemTrafficRule.MUX -> R.string.routing_transport_mux
    SystemTrafficRule.XUDP -> R.string.routing_transport_xudp
}

private fun SystemTrafficRule.supportResource(): Int = when (this) {
    SystemTrafficRule.TRAFFIC_SNIFFING -> R.string.routing_system_sniff_support
    SystemTrafficRule.DNS_HIJACK -> R.string.routing_system_dns_support
    SystemTrafficRule.ICMP_BYPASS -> R.string.routing_system_icmp_support
    SystemTrafficRule.BLOCK_QUIC -> R.string.routing_system_quic_support
    SystemTrafficRule.BLOCK_ADS -> R.string.routing_system_ads_support
    SystemTrafficRule.IPV6 -> R.string.settings_ipv6_support
    SystemTrafficRule.MUX -> R.string.routing_transport_mux_support
    SystemTrafficRule.XUDP -> R.string.routing_transport_xudp_support
}

private val SYSTEM_TRAFFIC_RULES = listOf(
    SystemTrafficRule.TRAFFIC_SNIFFING,
    SystemTrafficRule.DNS_HIJACK,
    SystemTrafficRule.ICMP_BYPASS,
    SystemTrafficRule.BLOCK_QUIC,
    SystemTrafficRule.BLOCK_ADS,
    SystemTrafficRule.IPV6
)

private val TRANSPORT_TRAFFIC_RULES = listOf(
    SystemTrafficRule.MUX,
    SystemTrafficRule.XUDP
)

@Composable
private fun ErrorSurface(message: String) {
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.medium,
        color = MaterialTheme.colorScheme.errorContainer,
        contentColor = MaterialTheme.colorScheme.onErrorContainer
    ) {
        Text(
            text = message,
            modifier = Modifier.padding(IDrugSpacing.md),
            style = MaterialTheme.typography.bodyMedium
        )
    }
}

@Composable
private fun TrafficRuleCard(
    rule: UserTrafficRule,
    enabled: Boolean,
    canMoveUp: Boolean,
    canMoveDown: Boolean,
    onToggle: (Boolean) -> Unit,
    onEdit: () -> Unit,
    onDelete: () -> Unit,
    onMove: (Int) -> Unit
) {
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = if (rule.enabled) {
            MaterialTheme.colorScheme.surfaceContainerHigh
        } else {
            MaterialTheme.colorScheme.surfaceContainerLow
        },
        contentColor = MaterialTheme.colorScheme.onSurface
    ) {
        Column(
            modifier = Modifier.padding(IDrugSpacing.md),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
        ) {
            Row(
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
                ) {
                    Text(
                        text = rule.name,
                        style = MaterialTheme.typography.titleMedium,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis
                    )
                    Text(
                        text = "${ruleTypeLabel(rule.type)} · ${rule.value}",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 3,
                        overflow = TextOverflow.Ellipsis
                    )
                }
                Switch(
                    checked = rule.enabled,
                    enabled = enabled,
                    onCheckedChange = onToggle
                )
            }
            GroupDivider()
            FlowRow(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
            ) {
                ActionBadge(rule.action)
                IconButton(onClick = onEdit, enabled = enabled) {
                    Icon(
                        Icons.Rounded.Edit,
                        contentDescription = stringResource(R.string.action_edit)
                    )
                }
                IconButton(
                    onClick = { onMove(-1) },
                    enabled = enabled && canMoveUp
                ) {
                    Icon(
                        Icons.Rounded.KeyboardArrowUp,
                        contentDescription = stringResource(R.string.routing_rule_move_up)
                    )
                }
                IconButton(
                    onClick = { onMove(1) },
                    enabled = enabled && canMoveDown
                ) {
                    Icon(
                        Icons.Rounded.KeyboardArrowDown,
                        contentDescription = stringResource(R.string.routing_rule_move_down)
                    )
                }
                IconButton(onClick = onDelete, enabled = enabled) {
                    Icon(
                        Icons.Rounded.Delete,
                        contentDescription = stringResource(R.string.action_delete),
                        tint = if (enabled) {
                            MaterialTheme.colorScheme.error
                        } else {
                            MaterialTheme.colorScheme.onSurfaceVariant
                        }
                    )
                }
            }
        }
    }
}

@Composable
private fun ActionBadge(action: TrafficRuleAction) {
    Surface(
        modifier = Modifier.heightIn(min = 48.dp),
        shape = MaterialTheme.shapes.small,
        color = actionContainerColor(action),
        contentColor = actionContentColor(action)
    ) {
        Box(
            modifier = Modifier.padding(horizontal = IDrugSpacing.sm),
            contentAlignment = Alignment.Center
        ) {
            Text(
                text = actionLabel(action),
                style = MaterialTheme.typography.labelLarge
            )
        }
    }
}

@Composable
private fun TrafficRuleEditorDialog(
    initial: UserTrafficRule?,
    onDismiss: () -> Unit,
    onSave: (UserTrafficRule) -> Unit
) {
    var name by remember(initial?.id) { mutableStateOf(initial?.name.orEmpty()) }
    var value by remember(initial?.id) { mutableStateOf(initial?.value.orEmpty()) }
    var type by remember(initial?.id) {
        mutableStateOf(initial?.type ?: DomainRuleType.DOMAIN_SUFFIX)
    }
    var action by remember(initial?.id) {
        mutableStateOf(initial?.action ?: TrafficRuleAction.DIRECT)
    }
    var typeExpanded by remember { mutableStateOf(false) }
    var localError by remember { mutableStateOf<String?>(null) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text(
                stringResource(
                    if (initial == null) R.string.routing_rule_add else R.string.routing_rule_edit
                )
            )
        },
        text = {
            Column(
                modifier = Modifier
                    .heightIn(max = 480.dp)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.md)
            ) {
                OutlinedTextField(
                    value = name,
                    onValueChange = { name = it },
                    modifier = Modifier.fillMaxWidth(),
                    singleLine = true,
                    label = { Text(stringResource(R.string.routing_rule_name)) }
                )
                ExposedDropdownMenuBox(
                    expanded = typeExpanded,
                    onExpandedChange = { typeExpanded = !typeExpanded }
                ) {
                    OutlinedTextField(
                        value = ruleTypeLabel(type),
                        onValueChange = {},
                        readOnly = true,
                        modifier = Modifier
                            .menuAnchor(ExposedDropdownMenuAnchorType.PrimaryNotEditable)
                            .fillMaxWidth(),
                        label = { Text(stringResource(R.string.routing_rule_condition)) },
                        trailingIcon = {
                            ExposedDropdownMenuDefaults.TrailingIcon(expanded = typeExpanded)
                        }
                    )
                    ExposedDropdownMenu(
                        expanded = typeExpanded,
                        onDismissRequest = { typeExpanded = false }
                    ) {
                        DomainRuleType.entries.forEach { option ->
                            androidx.compose.material3.DropdownMenuItem(
                                text = { Text(ruleTypeLabel(option)) },
                                onClick = {
                                    type = option
                                    typeExpanded = false
                                    localError = null
                                }
                            )
                        }
                    }
                }
                OutlinedTextField(
                    value = value,
                    onValueChange = {
                        value = it
                        localError = null
                    },
                    modifier = Modifier.fillMaxWidth(),
                    singleLine = true,
                    label = { Text(stringResource(R.string.routing_rule_value)) },
                    supportingText = { Text(ruleValueHint(type)) },
                    isError = localError != null
                )
                Text(
                    text = stringResource(R.string.routing_rule_action),
                    style = MaterialTheme.typography.labelLarge
                )
                FlowRow(
                    horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
                    verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
                ) {
                    TrafficRuleAction.entries.forEach { option ->
                        FilterChip(
                            selected = action == option,
                            onClick = { action = option },
                            label = { Text(actionLabel(option)) }
                        )
                    }
                }
                localError?.let {
                    Text(
                        text = it,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error
                    )
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    val candidate = initial?.copy(
                        name = name,
                        type = type,
                        value = value,
                        action = action
                    ) ?: UserTrafficRule.create(name, type, value, action)
                    runCatching { UserTrafficRuleValidator.validate(candidate) }
                        .onSuccess(onSave)
                        .onFailure {
                            localError = it.message ?: stringResourceFallback()
                        }
                }
            ) {
                Text(stringResource(R.string.action_save))
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(stringResource(R.string.action_cancel))
            }
        }
    )
}

@Composable
private fun ruleTypeLabel(type: DomainRuleType): String = stringResource(
    when (type) {
        DomainRuleType.DOMAIN_SUFFIX -> R.string.routing_rule_type_domain
        DomainRuleType.DOMAIN_KEYWORD -> R.string.routing_rule_type_keyword
        DomainRuleType.IP_CIDR -> R.string.routing_rule_type_ipv4
        DomainRuleType.IP_CIDR6 -> R.string.routing_rule_type_ipv6
    }
)

@Composable
private fun ruleValueHint(type: DomainRuleType): String = stringResource(
    when (type) {
        DomainRuleType.DOMAIN_SUFFIX -> R.string.routing_rule_hint_domain
        DomainRuleType.DOMAIN_KEYWORD -> R.string.routing_rule_hint_keyword
        DomainRuleType.IP_CIDR -> R.string.routing_rule_hint_ipv4
        DomainRuleType.IP_CIDR6 -> R.string.routing_rule_hint_ipv6
    }
)

@Composable
private fun actionLabel(action: TrafficRuleAction): String = stringResource(
    when (action) {
        TrafficRuleAction.VPN -> R.string.routing_rule_action_vpn
        TrafficRuleAction.DIRECT -> R.string.routing_rule_action_direct
        TrafficRuleAction.BLOCK -> R.string.routing_rule_action_block
    }
)

@Composable
private fun actionContainerColor(action: TrafficRuleAction): Color = when (action) {
    TrafficRuleAction.VPN -> MaterialTheme.colorScheme.primaryContainer
    TrafficRuleAction.DIRECT -> MaterialTheme.colorScheme.tertiaryContainer
    TrafficRuleAction.BLOCK -> MaterialTheme.colorScheme.errorContainer
}

@Composable
private fun actionContentColor(action: TrafficRuleAction): Color = when (action) {
    TrafficRuleAction.VPN -> MaterialTheme.colorScheme.onPrimaryContainer
    TrafficRuleAction.DIRECT -> MaterialTheme.colorScheme.onTertiaryContainer
    TrafficRuleAction.BLOCK -> MaterialTheme.colorScheme.onErrorContainer
}

private fun stringResourceFallback(): String = "Invalid rule"
