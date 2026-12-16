@file:OptIn(
    androidx.compose.foundation.layout.ExperimentalLayoutApi::class,
    androidx.compose.material3.ExperimentalMaterial3Api::class,
    androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class
)

package pw.idrug.connections.home

import androidx.compose.foundation.Image
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.animateContentSize
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.togetherWith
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
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Apps
import androidx.compose.material.icons.rounded.AutoAwesome
import androidx.compose.material.icons.rounded.Check
import androidx.compose.material.icons.rounded.ClearAll
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.DoneAll
import androidx.compose.material.icons.rounded.ErrorOutline
import androidx.compose.material.icons.rounded.MoreVert
import androidx.compose.material.icons.rounded.Route
import androidx.compose.material.icons.rounded.Save
import androidx.compose.material.icons.rounded.Search
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Checkbox
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExposedDropdownMenuAnchorType
import androidx.compose.material3.ExposedDropdownMenuBox
import androidx.compose.material3.ExposedDropdownMenuDefaults
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.RectangleShape
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import pw.idrug.connections.R
import pw.idrug.connections.connection.AppRoutingMode
import pw.idrug.connections.connection.GLOBAL_APP_ROUTING_KEY
import pw.idrug.connections.connection.WebsiteRoutingMode
import pw.idrug.connections.ui.components.IDrugEmptyState
import pw.idrug.connections.ui.components.IDrugErrorState
import pw.idrug.connections.ui.components.IDrugLeadingIconContainer
import pw.idrug.connections.ui.components.IDrugSectionHeading
import pw.idrug.connections.ui.components.IDrugStatusTone
import pw.idrug.connections.ui.theme.IDrugSize
import pw.idrug.connections.ui.theme.IDrugSpacing

internal fun shouldStackWebsiteRoutingOptions(
    availableWidthDp: Int,
    fontScale: Float
): Boolean = availableWidthDp < 320 || fontScale >= 1.3f

@Composable
fun RoutingScreen(
    state: HomeUiState,
    onShowSystem: (Boolean) -> Unit,
    onMode: (AppRoutingMode) -> Unit,
    onSearch: (String) -> Unit,
    onSelectedFilter: (Boolean) -> Unit,
    onToggleApp: (String) -> Unit,
    onClear: () -> Unit,
    onSelectAll: () -> Unit,
    onPreset: (AppBypassPreset) -> Unit,
    onOpenTrafficRules: () -> Unit,
    onSave: () -> Unit,
    onWebsiteRoutingMode: (WebsiteRoutingMode) -> Unit
) {
    val editor = state.routingEditor
    val visibleApps = remember(
        editor?.apps,
        editor?.selectedPackages,
        editor?.searchQuery,
        editor?.showSelectedOnly, editor?.showSystem, editor?.mode, editor?.subscriptionPackages
    ) {
        val apps = editor?.visibleApps.orEmpty()
        if (editor?.mode == AppRoutingMode.SUBSCRIPTION)
            apps.sortedByDescending { it.packageName in editor.subscriptionPackages.orEmpty() }
        else apps
    }
    val fullConfiguration = state.selectedLocation?.selectedVariant?.configuration?.takeIf { it.fullProfile?.hasRoutingRules == true }
    val showSave = editor?.locationId == GLOBAL_APP_ROUTING_KEY && editor.mode != AppRoutingMode.SUBSCRIPTION
    val readyEditor = editor?.takeUnless { it.loading && it.apps.isEmpty() }
    val subscriptionAvailable = readyEditor?.let { it.subscriptionPackages != null || it.extraExclusions.isNotEmpty() } == true

    BoxWithConstraints(Modifier.fillMaxSize()) {
        val screenMargin = if (maxWidth >= 600.dp) IDrugSpacing.lg else IDrugSpacing.md
        Scaffold(
            modifier = Modifier.fillMaxSize(),
            containerColor = MaterialTheme.colorScheme.surface,
            contentWindowInsets = WindowInsets(0),
            bottomBar = {
                editor?.takeIf { showSave }?.let { activeEditor ->
                    RoutingSaveBar(
                        busy = activeEditor.saving || activeEditor.loading,
                        enabled = !activeEditor.loading,
                        onSave = onSave,
                        horizontalPadding = screenMargin
                    )
                }
            }
        ) { scaffoldPadding ->
            Box(
                modifier = Modifier.fillMaxSize().padding(scaffoldPadding),
                contentAlignment = Alignment.TopCenter
            ) {
                LazyColumn(
                    modifier = Modifier
                        .widthIn(max = IDrugSize.contentMaxWidth)
                        .fillMaxSize(),
                    contentPadding = PaddingValues(
                        start = screenMargin,
                        top = IDrugSpacing.md,
                        end = screenMargin,
                        bottom = IDrugSpacing.lg
                    )
                ) {
                    item(key = "routing-heading") {
                        RoutingHeading(Modifier.padding(bottom = IDrugSpacing.md))
                    }

                    if (state.runtimeApply.phase != RuntimeApplyPhase.IDLE) {
                        item(key = "routing-runtime-apply") {
                            RuntimeApplyStatusCard(
                                state = state.runtimeApply,
                                modifier = Modifier.padding(bottom = IDrugSpacing.lg)
                            )
                        }
                    }

                    if (editor != null) {
                        item(key = "website-routing-mode") {
                            WebsiteRoutingPicker(
                                mode = when {
                                    fullConfiguration == null -> state.settings.websiteRoutingMode
                                    else -> WebsiteRoutingMode.GLOBAL
                                },
                                serverManaged = fullConfiguration != null,
                                enabled = !editor.saving,
                                onMode = onWebsiteRoutingMode,
                                modifier = Modifier.padding(bottom = IDrugSpacing.lg)
                            )
                        }
                    }

                    if (readyEditor != null) {
                        item(key = "routing-mode") {
                            RoutingModePicker(
                                mode = if (readyEditor.mode == AppRoutingMode.SUBSCRIPTION && !subscriptionAvailable)
                                    AppRoutingMode.ALL else readyEditor.mode,
                                subscriptionAvailable = subscriptionAvailable,
                                enabled = !readyEditor.loading && !readyEditor.saving,
                                onMode = onMode,
                                modifier = Modifier.padding(bottom = IDrugSpacing.lg)
                            )
                        }
                    }

                    item(key = "routing-traffic-rules") {
                        TrafficRulesEntryCard(
                            rules = state.trafficRules,
                            onOpen = onOpenTrafficRules,
                            modifier = Modifier.padding(bottom = IDrugSpacing.lg)
                        )
                    }

                    when {
                        readyEditor == null ->
                            item(key = "routing-loading") {
                                RoutingLoadingState(
                                    locationTitle = editor?.locationTitle,
                                    modifier = Modifier.padding(vertical = IDrugSpacing.xl)
                                )
                            }

                        else -> {
                            if (!readyEditor.error.isNullOrBlank()) {
                                item(key = "routing-error") {
                                    RoutingError(
                                        message = readyEditor.error,
                                        modifier = Modifier.padding(bottom = IDrugSpacing.md)
                                    )
                                }
                            }

                            if (readyEditor.mode == AppRoutingMode.ONLY_SELECTED ||
                                readyEditor.mode == AppRoutingMode.EXCEPT_SELECTED ||
                                (readyEditor.mode == AppRoutingMode.SUBSCRIPTION && subscriptionAvailable)) {
                                item(key = "routing-search") {
                                    ApplicationSearchField(
                                        query = readyEditor.searchQuery,
                                        enabled = !readyEditor.loading && !readyEditor.saving,
                                        onSearch = onSearch,
                                        modifier = Modifier.padding(bottom = IDrugSpacing.xs)
                                    )
                                }
                                item(key = "routing-list-controls") {
                                    RoutingListControls(
                                        selectedCount = readyEditor.apps.count { it.packageName in readyEditor.selectedPackages },
                                        showSelectedOnly = readyEditor.showSelectedOnly,
                                        visibleApps = visibleApps,
                                        selectedPackages = readyEditor.selectedPackages,
                                        enabled = !readyEditor.loading && !readyEditor.saving,
                                        onSelectedFilter = onSelectedFilter,
                                        onClear = onClear,
                                        onPreset = onPreset,
                                        onSelectAll = onSelectAll,
                                        modifier = Modifier.padding(bottom = IDrugSpacing.xs)
                                    )
                                }
                                item(key = "routing-system-apps-note") {
                                    FilterChip(selected = readyEditor.showSystem,
                                        onClick = { onShowSystem(!readyEditor.showSystem) },
                                        label = { Text(stringResource(R.string.routing_show_system)) })
                                }

                                if (visibleApps.isEmpty()) {
                                    item(key = "routing-no-apps") {
                                        NoApplicationsState(
                                            filtered = readyEditor.showSelectedOnly ||
                                                readyEditor.searchQuery.isNotBlank(),
                                            onResetFilters = {
                                                onSearch("")
                                                onSelectedFilter(false)
                                            },
                                            modifier = Modifier.padding(bottom = IDrugSpacing.lg)
                                        )
                                    }
                                } else {
                                    itemsIndexed(
                                        items = visibleApps,
                                        key = { _, app -> app.packageName },
                                        contentType = { _, _ -> "routing-app" }
                                    ) { index, app ->
                                        val itemCount = visibleApps.size
                                        ApplicationRouteRow(
                                            app = app,
                                            selected = app.packageName in readyEditor.selectedPackages,
                                            source = readyEditor.exclusionSource(app.packageName),
                                            recommended = readyEditor.mode == AppRoutingMode.EXCEPT_SELECTED &&
                                                AppBypassRecommendations.isRecommended(app.packageName),
                                            enabled = !readyEditor.loading && !readyEditor.saving,
                                            shape = routingRowShape(index, itemCount),
                                            showDivider = index < itemCount - 1,
                                            onClick = { onToggleApp(app.packageName) }
                                        )
                                    }
                                    item(key = "routing-list-bottom-space") {
                                        Spacer(Modifier.height(IDrugSpacing.lg))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun BypassRecommendationsCard(
    editor: AppRoutingEditorState,
    enabled: Boolean,
    onPreset: (AppBypassPreset) -> Unit,
    modifier: Modifier = Modifier
) {
    val presets = remember(editor.apps) {
        listOf(
            AppBypassPreset.YANDEX to R.string.routing_preset_yandex,
            AppBypassPreset.MARKETPLACES to R.string.routing_preset_marketplaces,
            AppBypassPreset.VK_MAIL to R.string.routing_preset_vk_mail,
            AppBypassPreset.BANKS_PAYMENTS to R.string.routing_preset_banks,
            AppBypassPreset.EVERYDAY_SERVICES to R.string.routing_preset_everyday
        ).mapNotNull { (preset, title) ->
            editor.recommendedPackages(preset).takeIf(Set<String>::isNotEmpty)
                ?.let { Triple(preset, title, it) }
        }
    }
    val allPackages = editor.recommendedBypassPackages
    val recommendationsActive = editor.mode == AppRoutingMode.EXCEPT_SELECTED
    val remainingCount = if (recommendationsActive) {
        (allPackages - editor.selectedPackages).size
    } else {
        allPackages.size
    }

    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.surfaceContainerHigh,
        contentColor = MaterialTheme.colorScheme.onSurface
    ) {
        Column(
            modifier = Modifier.padding(IDrugSpacing.md),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
        ) {
            Text(
                text = stringResource(R.string.routing_recommendations_title),
                style = MaterialTheme.typography.titleMedium
            )
            Text(
                text = stringResource(
                    R.string.routing_recommendations_support,
                    allPackages.size
                ),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
            ) {
                val allApplied = recommendationsActive && remainingCount == 0
                RecommendationPill(
                    selected = allApplied,
                    enabled = enabled,
                    onClick = {
                        if (!allApplied) onPreset(AppBypassPreset.ALL_RECOMMENDED)
                    },
                    label = if (remainingCount > 0) {
                        stringResource(
                            R.string.routing_recommendations_all,
                            remainingCount
                        )
                    } else {
                        stringResource(R.string.routing_recommendations_applied)
                    }
                )
                for ((preset, title, packages) in presets) {
                    val categoryRemaining = if (recommendationsActive) {
                        (packages - editor.selectedPackages).size
                    } else {
                        packages.size
                    }
                    val applied = recommendationsActive && categoryRemaining == 0
                    RecommendationPill(
                        selected = applied,
                        enabled = enabled,
                        onClick = {
                            if (!applied) onPreset(preset)
                        },
                        label = stringResource(
                            R.string.routing_recommendations_category,
                            stringResource(title),
                            categoryRemaining
                        )
                    )
                }
            }
        }
    }
}

@Composable
private fun RecommendationPill(
    selected: Boolean,
    enabled: Boolean,
    label: String,
    onClick: () -> Unit,
    modifier: Modifier = Modifier
) {
    Surface(
        onClick = onClick,
        enabled = enabled,
        modifier = modifier.heightIn(min = IDrugSize.touchTarget),
        shape = MaterialTheme.shapes.extraLarge,
        color = if (selected) {
            MaterialTheme.colorScheme.secondaryContainer
        } else {
            MaterialTheme.colorScheme.surfaceContainerHighest
        },
        contentColor = if (selected) {
            MaterialTheme.colorScheme.onSecondaryContainer
        } else {
            MaterialTheme.colorScheme.onSurface
        }
    ) {
        Row(
            modifier = Modifier.padding(
                horizontal = IDrugSpacing.md,
                vertical = IDrugSpacing.xs
            ),
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
            verticalAlignment = Alignment.CenterVertically
        ) {
            if (selected) {
                Icon(
                    imageVector = Icons.Rounded.Check,
                    contentDescription = null,
                    modifier = Modifier.size(18.dp)
                )
            }
            Text(text = label, style = MaterialTheme.typography.labelLarge)
        }
    }
}

@Composable
private fun RoutingHeading(modifier: Modifier = Modifier) {
    Text(
        text = stringResource(R.string.routing_support),
        modifier = modifier.fillMaxWidth(),
        style = MaterialTheme.typography.bodyMedium,
        color = MaterialTheme.colorScheme.onSurfaceVariant
    )
}

@Composable
private fun WebsiteRoutingPicker(
    mode: WebsiteRoutingMode,
    serverManaged: Boolean,
    enabled: Boolean,
    onMode: (WebsiteRoutingMode) -> Unit,
    modifier: Modifier = Modifier
) {
    Column(
        modifier = modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
    ) {
        IDrugSectionHeading(title = stringResource(R.string.settings_proxy_mode))
        if (serverManaged) {
            Surface(
                shape = MaterialTheme.shapes.large,
                color = MaterialTheme.colorScheme.surfaceContainerHigh
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(IDrugSpacing.md),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
                ) {
                    IDrugLeadingIconContainer(tone = IDrugStatusTone.Accent) {
                        Icon(Icons.Rounded.Route, contentDescription = null)
                    }
                    Column(
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
                    ) {
                        Text(
                            text = stringResource(R.string.settings_proxy_smart_managed_title),
                            style = MaterialTheme.typography.titleMedium
                        )
                        Text(
                            text = stringResource(R.string.settings_proxy_smart_managed),
                            style = MaterialTheme.typography.bodyMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }
            }
        }
        if (serverManaged) return@Column
        BoxWithConstraints(Modifier.fillMaxWidth()) {
            val stackOptions = shouldStackWebsiteRoutingOptions(
                availableWidthDp = maxWidth.value.toInt(),
                fontScale = LocalDensity.current.fontScale
            )
            if (stackOptions) {
                RoutingChoiceRows(
                    options = WebsiteRoutingMode.entries,
                    selected = mode,
                    enabled = enabled,
                    title = { websiteRoutingModeTitle(it, serverManaged) },
                    onSelect = onMode
                )
            } else {
                SingleChoiceSegmentedButtonRow(
                    modifier = Modifier.fillMaxWidth()
                ) {
                    WebsiteRoutingMode.entries.forEachIndexed { index, option ->
                        SegmentedButton(
                            selected = mode == option,
                            onClick = { onMode(option) },
                            shape = SegmentedButtonDefaults.itemShape(
                                index = index,
                                count = WebsiteRoutingMode.entries.size
                            ),
                            enabled = enabled,
                            modifier = Modifier
                                .weight(1f)
                                .heightIn(min = IDrugSize.touchTarget),
                            icon = {}
                        ) {
                            Text(
                                text = websiteRoutingModeTitle(option, serverManaged),
                                maxLines = 2,
                                overflow = TextOverflow.Ellipsis
                            )
                        }
                    }
                }
            }
        }
        if (!serverManaged || mode == WebsiteRoutingMode.SMART) RoutingChoiceSupport(websiteRoutingModeSupport(mode))
    }
}

@Composable
private fun websiteRoutingModeTitle(option: WebsiteRoutingMode, fullProfile: Boolean): String = when (option) {
    WebsiteRoutingMode.SMART -> stringResource(R.string.settings_proxy_rule)
    WebsiteRoutingMode.GLOBAL -> stringResource(if (fullProfile) R.string.routing_profile_rules else R.string.settings_proxy_global)
}

@Composable
private fun websiteRoutingModeSupport(option: WebsiteRoutingMode): String = when (option) {
    WebsiteRoutingMode.SMART -> stringResource(R.string.settings_proxy_rule_support)
    WebsiteRoutingMode.GLOBAL -> stringResource(R.string.settings_proxy_global_support)
}

@Composable
private fun RoutingModePicker(
    mode: AppRoutingMode,
    subscriptionAvailable: Boolean,
    enabled: Boolean,
    onMode: (AppRoutingMode) -> Unit,
    modifier: Modifier = Modifier
) {
    Column(
        modifier = modifier.fillMaxWidth(),
        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
    ) {
        IDrugSectionHeading(
            title = stringResource(R.string.routing_mode)
        )
        RoutingChoiceRows(
            options = AppRoutingMode.entries.filter { it != AppRoutingMode.SUBSCRIPTION || subscriptionAvailable },
            selected = mode,
            enabled = enabled,
            title = { routingModeTitle(it) },
            onSelect = onMode
        )
        RoutingChoiceSupport(routingModeSupport(mode))
    }
}

@Composable
private fun routingModeTitle(option: AppRoutingMode): String = when (option) {
    AppRoutingMode.SUBSCRIPTION -> stringResource(R.string.routing_mode_subscription)
    AppRoutingMode.ALL -> stringResource(R.string.routing_mode_all)
    AppRoutingMode.ONLY_SELECTED -> stringResource(R.string.routing_mode_only)
    AppRoutingMode.EXCEPT_SELECTED -> stringResource(R.string.routing_mode_except)
}

@Composable
private fun routingModeSupport(option: AppRoutingMode): String = when (option) {
    AppRoutingMode.SUBSCRIPTION -> stringResource(R.string.routing_mode_subscription_support)
    AppRoutingMode.ALL -> stringResource(R.string.routing_mode_all_support)
    AppRoutingMode.ONLY_SELECTED -> stringResource(R.string.routing_mode_only_support)
    AppRoutingMode.EXCEPT_SELECTED -> stringResource(R.string.routing_mode_except_support)
}

@Composable
private fun <T> RoutingChoiceRows(
    options: List<T>,
    selected: T,
    enabled: Boolean,
    title: @Composable (T) -> String,
    onSelect: (T) -> Unit,
    modifier: Modifier = Modifier
) {
    Column(modifier.fillMaxWidth()) {
        Column(Modifier.selectableGroup()) {
            options.forEachIndexed { index, option ->
                SettingsSegment(index, options.size) {
                RoutingChoiceRow(
                    selected = option == selected,
                    enabled = enabled,
                    title = title(option),
                    onClick = { onSelect(option) }
                )
                }
                if (index < options.lastIndex) {
                    GroupDivider(inset = true)
                }
            }
        }
    }
}

@Composable
private fun RoutingChoiceRow(
    selected: Boolean,
    enabled: Boolean,
    title: String,
    onClick: () -> Unit
) {
    val effectsSpec = MaterialTheme.motionScheme.fastEffectsSpec<androidx.compose.ui.graphics.Color>()
    val containerColor by animateColorAsState(
        targetValue = if (selected) {
            MaterialTheme.colorScheme.secondaryContainer
        } else {
            MaterialTheme.colorScheme.surfaceContainerLow
        },
        animationSpec = effectsSpec,
        label = "routing-choice-container"
    )
    val contentColor by animateColorAsState(
        targetValue = if (selected) {
            MaterialTheme.colorScheme.onSecondaryContainer
        } else {
            MaterialTheme.colorScheme.onSurface
        },
        animationSpec = effectsSpec,
        label = "routing-choice-content"
    )
    Surface(
        color = containerColor,
        contentColor = contentColor
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .defaultMinSize(minHeight = 56.dp)
                .selectable(
                    selected = selected,
                    enabled = enabled,
                    role = Role.RadioButton,
                    onClick = onClick
                )
                .padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.xs),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
        ) {
            RadioButton(
                selected = selected,
                enabled = enabled,
                onClick = null
            )
            Text(
                text = title,
                modifier = Modifier.weight(1f),
                style = MaterialTheme.typography.bodyLarge
            )
        }
    }
}

@Composable
private fun RoutingChoiceSupport(
    support: String,
    modifier: Modifier = Modifier
) {
    val effectsSpec = MaterialTheme.motionScheme.fastEffectsSpec<Float>()
    AnimatedContent(
        targetState = support,
        transitionSpec = { fadeIn(effectsSpec) togetherWith fadeOut(effectsSpec) },
        label = "routing-choice-support",
        modifier = modifier
            .fillMaxWidth()
            .animateContentSize(
                animationSpec = MaterialTheme.motionScheme.defaultSpatialSpec()
            )
    ) { text ->
        Text(
            text = text,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant
        )
    }
}

@Composable
private fun ApplicationSearchField(
    query: String,
    enabled: Boolean,
    onSearch: (String) -> Unit,
    modifier: Modifier = Modifier
) {
    val keyboardController = LocalSoftwareKeyboardController.current
    OutlinedTextField(
        value = query,
        onValueChange = onSearch,
        enabled = enabled,
        modifier = modifier.fillMaxWidth(),
        singleLine = true,
        leadingIcon = { Icon(Icons.Rounded.Search, contentDescription = null) },
        trailingIcon = {
            if (query.isNotEmpty()) {
                IconButton(onClick = { onSearch("") }, enabled = enabled) {
                    Icon(
                        imageVector = Icons.Rounded.Close,
                        contentDescription = stringResource(R.string.routing_clear)
                    )
                }
            }
        },
        label = { Text(stringResource(R.string.routing_search_apps)) },
        keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),
        keyboardActions = KeyboardActions(onSearch = { keyboardController?.hide() }),
        shape = MaterialTheme.shapes.extraLarge
    )
}

@Composable
private fun RoutingListControls(
    selectedCount: Int,
    showSelectedOnly: Boolean,
    visibleApps: List<InstalledAppModel>,
    selectedPackages: Set<String>,
    enabled: Boolean,
    onSelectedFilter: (Boolean) -> Unit,
    onClear: () -> Unit,
    onPreset: (AppBypassPreset) -> Unit,
    onSelectAll: () -> Unit,
    modifier: Modifier = Modifier
) {
    var menuExpanded by remember { mutableStateOf(false) }
    Row(
        modifier = modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
    ) {
        FilterChip(
            selected = showSelectedOnly,
            enabled = enabled,
            onClick = { onSelectedFilter(!showSelectedOnly) },
            label = {
                Text(stringResource(R.string.routing_selected_count, selectedCount))
            }
        )
        Spacer(Modifier.weight(1f))
        Box {
            IconButton(
                onClick = { menuExpanded = true },
                enabled = enabled
            ) {
                Icon(
                    imageVector = Icons.Rounded.MoreVert,
                    contentDescription = stringResource(R.string.routing_list_actions)
                )
            }
            DropdownMenu(
                expanded = menuExpanded,
                onDismissRequest = { menuExpanded = false }
            ) {
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.routing_clear)) },
                    leadingIcon = {
                        Icon(Icons.Rounded.ClearAll, contentDescription = null)
                    },
                    enabled = enabled && selectedCount > 0,
                    onClick = {
                        menuExpanded = false
                        onClear()
                    }
                )
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.routing_recommendations_short)) },
                    leadingIcon = {
                        Icon(Icons.Rounded.AutoAwesome, contentDescription = null)
                    },
                    enabled = enabled && visibleApps.isNotEmpty(),
                    onClick = {
                        menuExpanded = false
                        onPreset(AppBypassPreset.ALL_RECOMMENDED)
                    }
                )
                DropdownMenuItem(
                    text = { Text(stringResource(R.string.routing_select_visible)) },
                    leadingIcon = {
                        Icon(Icons.Rounded.DoneAll, contentDescription = null)
                    },
                    enabled = enabled &&
                        visibleApps.any { it.packageName !in selectedPackages },
                    onClick = {
                        menuExpanded = false
                        onSelectAll()
                    }
                )
            }
        }
    }
}

@Composable
private fun ApplicationRouteRow(
    app: InstalledAppModel,
    selected: Boolean,
    source: ExclusionSource?,
    recommended: Boolean,
    enabled: Boolean,
    shape: Shape,
    showDivider: Boolean,
    onClick: () -> Unit
) {
    val iconBitmap = remember(app.icon) { app.icon?.asImageBitmap() }
    val effectsSpec = MaterialTheme.motionScheme.fastEffectsSpec<androidx.compose.ui.graphics.Color>()
    val containerColor by animateColorAsState(
        targetValue = when {
            source == ExclusionSource.SUBSCRIPTION -> MaterialTheme.colorScheme.tertiaryContainer
            source == ExclusionSource.MANUAL -> MaterialTheme.colorScheme.primaryContainer
            selected -> MaterialTheme.colorScheme.secondaryContainer
            else -> MaterialTheme.colorScheme.surfaceContainerHigh
        },
        animationSpec = effectsSpec,
        label = "application-route-container"
    )
    val contentColor by animateColorAsState(
        targetValue = when {
            source == ExclusionSource.SUBSCRIPTION -> MaterialTheme.colorScheme.onTertiaryContainer
            source == ExclusionSource.MANUAL -> MaterialTheme.colorScheme.onPrimaryContainer
            selected -> MaterialTheme.colorScheme.onSecondaryContainer
            else -> MaterialTheme.colorScheme.onSurface
        },
        animationSpec = effectsSpec,
        label = "application-route-content"
    )

    Column(Modifier.fillMaxWidth()) {
        Surface(
            modifier = Modifier
                .fillMaxWidth()
                .toggleable(
                    value = selected,
                    enabled = enabled,
                    onValueChange = { onClick() },
                    role = Role.Checkbox
                )
                .heightIn(min = 80.dp),
            shape = shape,
            color = containerColor,
            contentColor = contentColor
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.xs),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm)
            ) {
                Box(
                    modifier = Modifier.size(IDrugSize.touchTarget),
                    contentAlignment = Alignment.Center
                ) {
                    if (iconBitmap != null) {
                        Image(
                            bitmap = iconBitmap,
                            contentDescription = null,
                            modifier = Modifier.size(40.dp)
                        )
                    } else {
                        Icon(
                            imageVector = Icons.Rounded.Apps,
                            contentDescription = null,
                            modifier = Modifier.size(28.dp),
                            tint = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                    }
                }
                Column(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)
                ) {
                    Text(
                        text = app.label,
                        style = MaterialTheme.typography.titleMedium,
                        maxLines = 2,
                        overflow = TextOverflow.Ellipsis
                    )
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)
                    ) {
                        Text(
                            text = app.packageName,
                            modifier = Modifier.weight(1f),
                            style = MaterialTheme.typography.bodySmall,
                            color = if (selected) {
                                contentColor
                            } else {
                                MaterialTheme.colorScheme.onSurfaceVariant
                            },
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis
                        )
                        if (recommended && source == null) RecommendationBadge()
                    }
                    if (source != null) {
                        Text(
                            text = stringResource(if (source == ExclusionSource.SUBSCRIPTION)
                                R.string.routing_excluded_subscription else R.string.routing_excluded_manual),
                            style = MaterialTheme.typography.labelMedium,
                            color = contentColor
                        )
                    }
                }
                Checkbox(
                    checked = selected,
                    enabled = enabled,
                    onCheckedChange = null,
                    modifier = Modifier.clearAndSetSemantics { }
                )
            }
        }
        if (showDivider) {
            GroupDivider(inset = true)
        }
    }
}

@Composable
private fun RecommendationBadge() {
    Surface(
        shape = MaterialTheme.shapes.small,
        color = MaterialTheme.colorScheme.tertiaryContainer,
        contentColor = MaterialTheme.colorScheme.onTertiaryContainer
    ) {
        Text(
            text = stringResource(R.string.routing_recommended_badge_short),
            modifier = Modifier.padding(
                horizontal = IDrugSpacing.xs,
                vertical = IDrugSpacing.xxs
            ),
            style = MaterialTheme.typography.labelSmall,
            maxLines = 1
        )
    }
}

@Composable
private fun routingRowShape(index: Int, itemCount: Int): Shape = when {
    itemCount <= 1 -> MaterialTheme.shapes.large
    index == 0 -> RoundedCornerShape(
        topStart = IDrugSpacing.md,
        topEnd = IDrugSpacing.md,
        bottomEnd = 0.dp,
        bottomStart = 0.dp
    )
    index == itemCount - 1 -> RoundedCornerShape(
        topStart = 0.dp,
        topEnd = 0.dp,
        bottomEnd = IDrugSpacing.md,
        bottomStart = IDrugSpacing.md
    )
    else -> RectangleShape
}

@Composable
private fun RoutingLoadingState(
    locationTitle: String?,
    modifier: Modifier = Modifier
) {
    Box(
        modifier = modifier
            .fillMaxWidth()
            .heightIn(min = 192.dp),
        contentAlignment = Alignment.Center
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.md)
        ) {
            LoadingIndicator()
            Text(
                text = locationTitle ?: stringResource(R.string.routing_support),
                style = MaterialTheme.typography.bodyMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant
            )
        }
    }
}

@Composable
private fun RoutingError(
    message: String,
    modifier: Modifier = Modifier
) {
    IDrugErrorState(
        title = message,
        modifier = modifier.semantics { liveRegion = LiveRegionMode.Assertive },
        icon = {
            Icon(
                imageVector = Icons.Rounded.ErrorOutline,
                contentDescription = null
            )
        }
    )
}

@Composable
private fun NoRoutingProfile(modifier: Modifier = Modifier) {
    IDrugEmptyState(
        title = stringResource(R.string.home_no_profile_selected),
        description = stringResource(R.string.routing_no_profile_support),
        modifier = modifier,
        icon = {
            Icon(
                imageVector = Icons.Rounded.Route,
                contentDescription = null
            )
        }
    )
}

@Composable
private fun NoApplicationsState(
    filtered: Boolean,
    onResetFilters: () -> Unit,
    modifier: Modifier = Modifier
) {
    IDrugEmptyState(
        title = stringResource(
            if (filtered) R.string.routing_no_matches else R.string.routing_no_user_apps
        ),
        description = stringResource(R.string.routing_system_apps_hidden),
        actionLabel = if (filtered) stringResource(R.string.routing_clear) else null,
        onAction = if (filtered) onResetFilters else null,
        modifier = modifier,
        icon = {
            Icon(
                imageVector = Icons.Rounded.Apps,
                contentDescription = null
            )
        }
    )
}

@Composable
private fun RoutingSaveBar(
    busy: Boolean,
    enabled: Boolean,
    onSave: () -> Unit,
    horizontalPadding: Dp,
    modifier: Modifier = Modifier
) {
    Surface(
        modifier = modifier.fillMaxWidth(),
        color = MaterialTheme.colorScheme.surfaceContainer,
        tonalElevation = 3.dp
    ) {
        Box(
            modifier = Modifier.fillMaxWidth(),
            contentAlignment = Alignment.Center
        ) {
            Button(
                onClick = onSave,
                shapes = ButtonDefaults.shapesFor(IDrugSize.touchTarget),
                enabled = enabled && !busy,
                modifier = Modifier
                    .padding(
                        horizontal = horizontalPadding,
                        vertical = IDrugSpacing.sm
                    )
                    .widthIn(max = IDrugSize.contentMaxWidth - IDrugSpacing.xxl)
                    .fillMaxWidth()
                    .heightIn(min = IDrugSize.touchTarget),
                contentPadding = ButtonDefaults.contentPaddingFor(IDrugSize.touchTarget)
            ) {
                if (busy) {
                    LoadingIndicator(
                        modifier = Modifier.size(20.dp),
                        color = MaterialTheme.colorScheme.onPrimary
                    )
                } else {
                    Icon(Icons.Rounded.Save, contentDescription = null)
                }
                Spacer(Modifier.width(IDrugSpacing.xs))
                Text(stringResource(R.string.routing_save))
            }
        }
    }
}
