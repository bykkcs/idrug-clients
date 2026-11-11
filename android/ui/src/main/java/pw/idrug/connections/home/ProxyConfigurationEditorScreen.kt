@file:OptIn(androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class)

package pw.idrug.connections.home

import androidx.activity.compose.PredictiveBackHandler
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.rounded.Restore
import androidx.compose.material.icons.rounded.Save
import androidx.compose.material.icons.rounded.WarningAmber
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.ExposedDropdownMenuAnchorType
import androidx.compose.material3.ExposedDropdownMenuBox
import androidx.compose.material3.ExposedDropdownMenuDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.LoadingIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.MediumFlexibleTopAppBar
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBarDefaults
import androidx.compose.material3.TopAppBarScrollBehavior
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.mapSaver
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalWindowInfo
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.flow.collect
import pw.idrug.connections.R
import pw.idrug.connections.connection.ConnectionState
import pw.idrug.connections.engine.data.model.NaiveProtocol
import pw.idrug.connections.engine.data.model.OutboundProtocol
import pw.idrug.connections.engine.data.model.TlsFingerprint
import pw.idrug.connections.engine.data.model.TlsVersion
import pw.idrug.connections.engine.data.model.XHttpMode
import pw.idrug.connections.ui.theme.IDrugSize
import pw.idrug.connections.ui.theme.IDrugSpacing

internal fun resolveAmneziaEditorMinLines(
    availableHeightDp: Int,
    fontScale: Float
): Int = when {
    availableHeightDp < 480 || fontScale >= 1.5f -> 8
    availableHeightDp < 600 || fontScale >= 1.3f -> 10
    else -> 14
}

@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun ProxyConfigurationEditorScreen(
    editor: ConfigurationEditorState,
    connectionState: ConnectionState,
    snackbarHostState: SnackbarHostState,
    onDismiss: () -> Unit,
    onSave: (pw.idrug.connections.engine.data.model.ProxyConfiguration) -> Unit
) {
    val initial = remember(editor.configuration) {
        ProxyConfigurationDraft.from(editor.configuration)
    }
    var draft by rememberSaveable(
        editor.locationId,
        editor.configuration.id.toString(),
        stateSaver = ProxyConfigurationDraftSaver
    ) {
        mutableStateOf(initial)
    }
    var errors by rememberSaveable(editor.locationId) {
        mutableStateOf(emptyMap<ProxyConfigurationField, String>())
    }
    val initialAmneziaWgConfig = remember(editor.configuration) {
        editor.configuration.amneziaWgConfig.orEmpty()
    }
    // Private keys must not be written into Android's saved-instance-state Bundle.
    var amneziaWgConfig by remember(editor.locationId, editor.configuration.id) {
        mutableStateOf(initialAmneziaWgConfig)
    }
    var showDiscard by rememberSaveable(editor.locationId) { mutableStateOf(false) }
    val isAmneziaWg = draft.outboundProtocol == OutboundProtocol.AMNEZIA_WG
    val dirty = draft != initial || (isAmneziaWg && amneziaWgConfig != initialAmneziaWgConfig)
    val blocked = editor.saving || connectionState == ConnectionState.CONNECTING ||
        connectionState == ConnectionState.DISCONNECTING
    val density = LocalDensity.current
    val windowSize = LocalWindowInfo.current.containerSize
    val availableHeightDp = with(density) {
        windowSize.height.toDp().value.toInt()
    }
    val horizontalContentPadding = if (with(density) { windowSize.width.toDp() } >= 600.dp) {
        IDrugSpacing.lg
    } else {
        IDrugSpacing.md
    }
    val amneziaEditorMinLines = resolveAmneziaEditorMinLines(
        availableHeightDp = availableHeightDp,
        fontScale = density.fontScale
    )

    fun requestClose() {
        if (dirty && !editor.saving) showDiscard = true else onDismiss()
    }
    fun saveDraft() {
        val nextErrors = draft.validate(amneziaWgConfig.takeIf { isAmneziaWg })
        errors = nextErrors
        if (nextErrors.isEmpty()) {
            onSave(draft.build(editor.configuration, amneziaWgConfig.takeIf { isAmneziaWg }))
        }
    }
    var predictiveBackProgress by remember { mutableFloatStateOf(0f) }
    PredictiveBackHandler(enabled = true) { progress ->
        var completed = false
        try {
            progress.collect { event -> predictiveBackProgress = event.progress }
            completed = true
        } finally {
            if (completed && !editor.saving) requestClose()
            predictiveBackProgress = 0f
        }
    }

    val topAppBarScrollBehavior = TopAppBarDefaults.exitUntilCollapsedScrollBehavior()
    Surface(
        modifier = Modifier
            .fillMaxSize()
            .graphicsLayer {
                translationX = 28.dp.toPx() * predictiveBackProgress
                val scale = 1f - predictiveBackProgress * 0.025f
                scaleX = scale
                scaleY = scale
                alpha = 1f - predictiveBackProgress * 0.08f
            },
        color = MaterialTheme.colorScheme.surface
    ) {
        Scaffold(
            modifier = Modifier.nestedScroll(topAppBarScrollBehavior.nestedScrollConnection),
            snackbarHost = { IDrugSnackbarHost(snackbarHostState) },
            bottomBar = {
                EditorActionBar(
                    dirty = dirty,
                    saving = editor.saving,
                    enabled = !blocked,
                    horizontalPadding = horizontalContentPadding,
                    onReset = {
                        draft = initial
                        amneziaWgConfig = initialAmneziaWgConfig
                        errors = emptyMap()
                    },
                    onSave = ::saveDraft,
                )
            },
            topBar = {
                EditorTopBar(
                    emoji = editor.locationEmoji,
                    title = editor.locationTitle,
                    saving = editor.saving,
                    onBack = ::requestClose,
                    scrollBehavior = topAppBarScrollBehavior,
                )
            }
        ) { padding ->
            LazyColumn(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(padding),
                contentPadding = PaddingValues(
                    start = horizontalContentPadding,
                    end = horizontalContentPadding,
                    top = 0.dp,
                    bottom = IDrugSpacing.xxl
                ),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
                horizontalAlignment = Alignment.CenterHorizontally
            ) {
                item(key = "editor-protocol") {
                    Text(
                        text = draft.outboundProtocol.displayName,
                        style = MaterialTheme.typography.labelLarge,
                        color = MaterialTheme.colorScheme.primary,
                        modifier = Modifier
                            .widthIn(max = IDrugSize.contentMaxWidth)
                            .fillMaxWidth()
                            .padding(horizontal = IDrugSpacing.xs)
                    )
                }
                item(key = "editor-fields") {
                    Column(
                        modifier = Modifier.widthIn(max = IDrugSize.contentMaxWidth).fillMaxWidth(),
                        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.md)
                    ) {
                        if (editor.subscriptionBacked) {
                            WarningBanner(stringResource(R.string.configuration_subscription_warning))
                        }
                        if (editor.connected) {
                            WarningBanner(stringResource(R.string.configuration_reconnect_warning))
                        }
                        editor.error?.let { WarningBanner(it) }
                        EditorSection(stringResource(R.string.configuration_general)) {
                            EditorTextField(
                                value = draft.name,
                                onValueChange = { draft = draft.copy(name = it) },
                                label = stringResource(R.string.editor_name),
                                error = fieldError(errors, ProxyConfigurationField.NAME)
                            )
                            if (!isAmneziaWg) {
                                EditorTextField(
                                    value = draft.address,
                                    onValueChange = { draft = draft.copy(address = it) },
                                    label = stringResource(R.string.editor_address),
                                    error = fieldError(errors, ProxyConfigurationField.ADDRESS)
                                )
                                EditorTextField(
                                    value = draft.port,
                                    onValueChange = { draft = draft.copy(port = it.filter(Char::isDigit).take(5)) },
                                    label = stringResource(R.string.editor_port),
                                    error = fieldError(errors, ProxyConfigurationField.PORT)
                                )
                                EnumDropdown(
                                    label = stringResource(R.string.editor_protocol),
                                    value = draft.outboundProtocol.displayName,
                                    values = OutboundProtocol.entries
                                        .filterNot { it == OutboundProtocol.AMNEZIA_WG }
                                        .map { it.displayName to it },
                                    onSelected = { draft = draft.copy(outboundProtocol = it) }
                                )
                                AnimatedEditorFields(
                                    visible = draft.outboundProtocol == OutboundProtocol.VLESS
                                ) {
                                    EditorTextField(
                                        value = draft.uuid,
                                        onValueChange = { draft = draft.copy(uuid = it) },
                                        label = stringResource(R.string.editor_uuid),
                                        error = fieldError(errors, ProxyConfigurationField.UUID)
                                    )
                                    EnumDropdown(
                                        label = stringResource(R.string.editor_encryption),
                                        value = draft.encryption.ifBlank { "none" },
                                        values = optionPairs(
                                            current = draft.encryption.ifBlank { "none" },
                                            options = listOf("none")
                                        ),
                                        onSelected = { draft = draft.copy(encryption = it) }
                                    )
                                    EnumDropdown(
                                        label = stringResource(R.string.editor_flow),
                                        value = flowTitle(draft.flow, stringResource(R.string.editor_none)),
                                        values = flowOptionPairs(
                                            current = draft.flow,
                                            noneTitle = stringResource(R.string.editor_none)
                                        ),
                                        onSelected = { draft = draft.copy(flow = it) }
                                    )
                                }
                            }
                        }
                        if (isAmneziaWg) {
                            EditorSection(stringResource(R.string.configuration_amneziawg)) {
                                AmneziaWgConfigField(
                                    value = amneziaWgConfig,
                                    onValueChange = {
                                        amneziaWgConfig = it
                                        errors = errors - ProxyConfigurationField.AMNEZIA_WG_CONFIG
                                    },
                                    error = fieldError(
                                        errors,
                                        ProxyConfigurationField.AMNEZIA_WG_CONFIG
                                    ),
                                    minLines = amneziaEditorMinLines
                                )
                            }
                        } else {
                            EditorSection(stringResource(R.string.configuration_transport)) {
                            if (draft.outboundProtocol == OutboundProtocol.VLESS) {
                                EnumDropdown(
                                    label = stringResource(R.string.editor_transport),
                                    value = transportTitle(draft.transport),
                                    values = listOf("tcp", "ws", "httpupgrade", "xhttp", "grpc")
                                        .map { transportTitle(it) to it },
                                    onSelected = { draft = draft.copy(transport = it) }
                                )
                                AnimatedEditorFields(
                                    visible = draft.transport in listOf("ws", "httpupgrade", "xhttp")
                                ) {
                                    EditorTextField(draft.host, { draft = draft.copy(host = it) }, stringResource(R.string.editor_host))
                                    EditorTextField(draft.path, { draft = draft.copy(path = it) }, stringResource(R.string.editor_path))
                                }
                                AnimatedEditorFields(visible = draft.transport == "xhttp") {
                                    EnumDropdown(
                                        label = stringResource(R.string.editor_xhttp_mode),
                                        value = draft.xhttpMode.displayName,
                                        values = XHttpMode.entries.map { it.displayName to it },
                                        onSelected = { draft = draft.copy(xhttpMode = it) }
                                    )
                                }
                                AnimatedEditorFields(visible = draft.transport == "grpc") {
                                    EditorTextField(draft.grpcServiceName, { draft = draft.copy(grpcServiceName = it) }, stringResource(R.string.editor_grpc_service))
                                    EditorTextField(draft.grpcAuthority, { draft = draft.copy(grpcAuthority = it) }, stringResource(R.string.editor_authority))
                                }
                            } else {
                                Text(transportTitle("tcp"), style = MaterialTheme.typography.bodyLarge)
                            }
                        }
                            EditorSection(stringResource(R.string.configuration_security)) {
                            AnimatedEditorFields(
                                visible = draft.outboundProtocol == OutboundProtocol.VLESS
                            ) {
                                EnumDropdown(
                                    label = stringResource(R.string.editor_security),
                                    value = draft.security,
                                    values = listOf("tls", "reality").map { it to it },
                                    onSelected = { draft = draft.copy(security = it, allowInsecure = false) }
                                )
                            }
                            AnimatedEditorFields(
                                visible = draft.outboundProtocol == OutboundProtocol.TROJAN ||
                                    draft.security in listOf("tls", "reality")
                            ) {
                                EditorTextField(draft.sni, { draft = draft.copy(sni = it) }, stringResource(R.string.editor_sni), fieldError(errors, ProxyConfigurationField.REALITY_SNI))
                                EnumDropdown(
                                    label = stringResource(R.string.editor_fingerprint),
                                    value = draft.fingerprint.displayName,
                                    values = TlsFingerprint.pickerFingerprints.map { it.displayName to it },
                                    onSelected = { draft = draft.copy(fingerprint = it) }
                                )
                            }
                            AnimatedEditorFields(
                                visible = draft.security == "reality" &&
                                    draft.outboundProtocol == OutboundProtocol.VLESS
                            ) {
                                EditorTextField(draft.realityPublicKey, { draft = draft.copy(realityPublicKey = it) }, stringResource(R.string.editor_reality_public_key), fieldError(errors, ProxyConfigurationField.REALITY_PUBLIC_KEY))
                                EditorTextField(draft.realityShortId, { draft = draft.copy(realityShortId = it) }, stringResource(R.string.editor_short_id), fieldError(errors, ProxyConfigurationField.REALITY_SHORT_ID))
                            }
                            AnimatedEditorFields(
                                visible = draft.outboundProtocol == OutboundProtocol.TROJAN ||
                                    draft.security == "tls"
                            ) {
                                EditorTextField(draft.alpn, { draft = draft.copy(alpn = it) }, stringResource(R.string.editor_alpn))
                                EnumDropdown(
                                    label = stringResource(R.string.editor_min_tls),
                                    value = draft.minTlsVersion?.displayName ?: stringResource(R.string.editor_default),
                                    values = listOf(stringResource(R.string.editor_default) to null) + TlsVersion.entries.map { it.displayName to it },
                                    onSelected = { draft = draft.copy(minTlsVersion = it) }
                                )
                                EnumDropdown(
                                    label = stringResource(R.string.editor_max_tls),
                                    value = draft.maxTlsVersion?.displayName ?: stringResource(R.string.editor_default),
                                    values = listOf(stringResource(R.string.editor_default) to null) + TlsVersion.entries.map { it.displayName to it },
                                    onSelected = { draft = draft.copy(maxTlsVersion = it) }
                                )
                                if (draft.allowInsecure) {
                                    TextButton(onClick = { draft = draft.copy(allowInsecure = false) }) {
                                        Text(stringResource(R.string.play_verified_tls))
                                    }
                                } else {
                                    Text(stringResource(R.string.play_verified_tls), style = MaterialTheme.typography.bodyMedium)
                                }
                            }
                        }
                            if (
                                draft.outboundProtocol == OutboundProtocol.TROJAN ||
                                draft.outboundProtocol == OutboundProtocol.SHADOWSOCKS ||
                                draft.outboundProtocol == OutboundProtocol.SOCKS5 ||
                                draft.outboundProtocol.isNaive
                            ) {
                                EditorSection(stringResource(R.string.configuration_advanced)) {
                                    AnimatedEditorFields(
                                        visible = draft.outboundProtocol == OutboundProtocol.TROJAN
                                    ) {
                                        EditorTextField(draft.trojanPassword, { draft = draft.copy(trojanPassword = it) }, stringResource(R.string.editor_password), fieldError(errors, ProxyConfigurationField.TROJAN_PASSWORD), password = true)
                                    }
                                    AnimatedEditorFields(
                                        visible = draft.outboundProtocol == OutboundProtocol.SHADOWSOCKS
                                    ) {
                                        EditorTextField(draft.ssMethod, { draft = draft.copy(ssMethod = it) }, stringResource(R.string.editor_method), fieldError(errors, ProxyConfigurationField.SHADOWSOCKS_METHOD))
                                        EditorTextField(draft.ssPassword, { draft = draft.copy(ssPassword = it) }, stringResource(R.string.editor_password), fieldError(errors, ProxyConfigurationField.SHADOWSOCKS_PASSWORD), password = true)
                                    }
                                    AnimatedEditorFields(
                                        visible = draft.outboundProtocol == OutboundProtocol.SOCKS5
                                    ) {
                                        EditorTextField(draft.socks5Username, { draft = draft.copy(socks5Username = it) }, stringResource(R.string.editor_username))
                                        EditorTextField(draft.socks5Password, { draft = draft.copy(socks5Password = it) }, stringResource(R.string.editor_password), password = true)
                                    }
                                    AnimatedEditorFields(visible = draft.outboundProtocol.isNaive) {
                                        EnumDropdown(
                                            label = stringResource(R.string.editor_naive_protocol),
                                            value = if (draft.naiveProtocol == NaiveProtocol.HTTP2) "HTTP/2" else "HTTP/1.1",
                                            values = listOf("HTTP/1.1" to NaiveProtocol.HTTP11, "HTTP/2" to NaiveProtocol.HTTP2),
                                            onSelected = { draft = draft.copy(naiveProtocol = it) }
                                        )
                                        EditorTextField(draft.naiveUsername, { draft = draft.copy(naiveUsername = it) }, stringResource(R.string.editor_username), fieldError(errors, ProxyConfigurationField.NAIVE_USERNAME))
                                        EditorTextField(draft.naivePassword, { draft = draft.copy(naivePassword = it) }, stringResource(R.string.editor_password), fieldError(errors, ProxyConfigurationField.NAIVE_PASSWORD), password = true)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    if (showDiscard) {
        AlertDialog(
            onDismissRequest = { showDiscard = false },
            title = { Text(stringResource(R.string.configuration_discard_title)) },
            text = { Text(stringResource(R.string.configuration_discard_support)) },
            confirmButton = {
                TextButton(onClick = onDismiss) { Text(stringResource(R.string.discard)) }
            },
            dismissButton = {
                TextButton(onClick = { showDiscard = false }) { Text(stringResource(R.string.cancel)) }
            }
        )
    }
}

@Composable
private fun EditorTopBar(
    emoji: String,
    title: String,
    saving: Boolean,
    onBack: () -> Unit,
    scrollBehavior: TopAppBarScrollBehavior,
) {
    MediumFlexibleTopAppBar(
        title = {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
            ) {
                Text(
                    text = emoji,
                    maxLines = 1,
                )
                Text(
                    text = title,
                    modifier = Modifier.weight(1f),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
        },
        navigationIcon = {
            IconButton(
                onClick = onBack,
                enabled = !saving,
                colors = IconButtonDefaults.iconButtonColors(
                    containerColor = MaterialTheme.colorScheme.surfaceContainer,
                    contentColor = MaterialTheme.colorScheme.onSurfaceVariant
                )
            ) {
                Icon(
                    Icons.AutoMirrored.Rounded.ArrowBack,
                    stringResource(R.string.cancel)
                )
            }
        },
        colors = TopAppBarDefaults.topAppBarColors(
            containerColor = MaterialTheme.colorScheme.surface,
            scrolledContainerColor = MaterialTheme.colorScheme.surfaceContainer,
        ),
        scrollBehavior = scrollBehavior,
    )
}

@Composable
private fun EditorActionBar(
    dirty: Boolean,
    saving: Boolean,
    enabled: Boolean,
    horizontalPadding: Dp,
    onReset: () -> Unit,
    onSave: () -> Unit,
) {
    Surface(
        color = MaterialTheme.colorScheme.surfaceContainer,
        tonalElevation = 3.dp,
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .padding(horizontal = horizontalPadding, vertical = IDrugSpacing.sm),
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            OutlinedButton(
                onClick = onReset,
                enabled = dirty && !saving,
                modifier = Modifier.heightIn(min = 56.dp),
            ) {
                Icon(Icons.Rounded.Restore, contentDescription = null)
                Text(
                    text = stringResource(R.string.discard),
                    modifier = Modifier.padding(start = IDrugSpacing.xs),
                )
            }
            Button(
                onClick = onSave,
                enabled = dirty && enabled,
                modifier = Modifier.weight(1f).heightIn(min = 56.dp),
            ) {
                if (saving) {
                    LoadingIndicator(Modifier.size(24.dp))
                } else {
                    Icon(Icons.Rounded.Save, contentDescription = null)
                }
                Text(
                    text = stringResource(R.string.save),
                    modifier = Modifier.padding(start = IDrugSpacing.xs),
                )
            }
        }
    }
}

@Composable
private fun EditorSection(title: String, content: @Composable ColumnScope.() -> Unit) {
    Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm), modifier = Modifier.fillMaxWidth()) {
        Text(
            text = title,
            modifier = Modifier.padding(start = IDrugSpacing.xs).semantics { heading() },
            style = MaterialTheme.typography.titleMedium,
            color = MaterialTheme.colorScheme.primary,
        )
        Surface(
            modifier = Modifier.fillMaxWidth(),
            shape = MaterialTheme.shapes.extraLarge,
            color = MaterialTheme.colorScheme.surfaceContainerLow,
        ) {
            Column(
                modifier = Modifier.padding(IDrugSpacing.md),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
                content = content,
            )
        }
    }
}

@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
private fun ColumnScope.AnimatedEditorFields(
    visible: Boolean,
    content: @Composable ColumnScope.() -> Unit
) {
    val spatialSpec = MaterialTheme.motionScheme.defaultSpatialSpec<IntSize>()
    val effectsSpec = MaterialTheme.motionScheme.fastEffectsSpec<Float>()
    AnimatedVisibility(
        visible = visible,
        enter = expandVertically(animationSpec = spatialSpec) + fadeIn(effectsSpec),
        exit = shrinkVertically(animationSpec = spatialSpec) + fadeOut(effectsSpec)
    ) {
        Column(
            modifier = Modifier.fillMaxWidth(),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
            content = content
        )
    }
}

@Composable
private fun WarningBanner(text: String) {
    Surface(
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.tertiaryContainer,
        contentColor = MaterialTheme.colorScheme.onTertiaryContainer
    ) {
        Row(
            modifier = Modifier.fillMaxWidth().padding(IDrugSpacing.md),
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Icon(Icons.Rounded.WarningAmber, contentDescription = null)
            Text(text, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f))
        }
    }
}

@Composable
private fun EditorTextField(
    value: String,
    onValueChange: (String) -> Unit,
    label: String,
    error: String? = null,
    password: Boolean = false
) {
    OutlinedTextField(
        value = value,
        onValueChange = onValueChange,
        label = { Text(label) },
        isError = error != null,
        supportingText = { if (error != null) Text(error) },
        visualTransformation = if (password) PasswordVisualTransformation() else androidx.compose.ui.text.input.VisualTransformation.None,
        singleLine = true,
        modifier = Modifier.fillMaxWidth()
    )
}

@Composable
private fun AmneziaWgConfigField(
    value: String,
    onValueChange: (String) -> Unit,
    error: String?,
    minLines: Int
) {
    OutlinedTextField(
        value = value,
        onValueChange = onValueChange,
        label = { Text(stringResource(R.string.editor_amneziawg_config)) },
        isError = error != null,
        supportingText = {
            Text(error ?: stringResource(R.string.editor_amneziawg_config_support))
        },
        textStyle = MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace),
        keyboardOptions = KeyboardOptions(
            capitalization = KeyboardCapitalization.None,
            autoCorrectEnabled = false,
            keyboardType = KeyboardType.Ascii
        ),
        singleLine = false,
        minLines = minLines,
        maxLines = 28,
        modifier = Modifier.fillMaxWidth()
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun <T> EnumDropdown(
    label: String,
    value: String,
    values: List<Pair<String, T>>,
    onSelected: (T) -> Unit
) {
    var expanded by rememberSaveable { mutableStateOf(false) }
    ExposedDropdownMenuBox(expanded = expanded, onExpandedChange = { expanded = it }) {
        OutlinedTextField(
            value = value,
            onValueChange = {},
            readOnly = true,
            label = { Text(label) },
            trailingIcon = { ExposedDropdownMenuDefaults.TrailingIcon(expanded = expanded) },
            modifier = Modifier
                .menuAnchor(ExposedDropdownMenuAnchorType.PrimaryNotEditable)
                .fillMaxWidth()
        )
        ExposedDropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
            values.forEach { (title, item) ->
                DropdownMenuItem(
                    text = { Text(title) },
                    onClick = { expanded = false; onSelected(item) }
                )
            }
        }
    }
}

@Composable
private fun SwitchRow(label: String, checked: Boolean, onCheckedChange: (Boolean) -> Unit) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically
    ) {
        Text(label, style = MaterialTheme.typography.bodyLarge, modifier = Modifier.weight(1f))
        Switch(checked = checked, onCheckedChange = onCheckedChange)
    }
}

@Composable
private fun fieldError(
    errors: Map<ProxyConfigurationField, String>,
    field: ProxyConfigurationField
): String? = when (errors[field]) {
    "required" -> stringResource(R.string.error_required)
    "port" -> stringResource(R.string.error_port)
    "uuid" -> stringResource(R.string.error_uuid)
    "public_key" -> stringResource(R.string.error_reality_public_key)
    "hex" -> stringResource(R.string.error_short_id)
    "awg_config" -> stringResource(R.string.error_amneziawg_config)
    else -> null
}

private fun transportTitle(transport: String): String = when (transport) {
    "tcp" -> "TCP"
    "ws" -> "WebSocket"
    "httpupgrade" -> "HTTP Upgrade"
    "xhttp" -> "XHTTP"
    "grpc" -> "gRPC"
    else -> transport.uppercase()
}

private fun optionPairs(current: String, options: List<String>): List<Pair<String, String>> =
    (options + current.takeIf(String::isNotBlank))
        .filterNotNull()
        .distinct()
        .map { it to it }

private fun flowTitle(value: String, noneTitle: String): String = value.ifBlank { noneTitle }

private fun flowOptionPairs(current: String, noneTitle: String): List<Pair<String, String>> =
    listOf(
        noneTitle to "",
        "xtls-rprx-vision" to "xtls-rprx-vision",
        "xtls-rprx-vision-udp443" to "xtls-rprx-vision-udp443"
    ).let { base ->
        if (current.isBlank() || base.any { it.second == current }) base else base + (current to current)
    }

private val ProxyConfigurationDraftSaver = mapSaver(
    save = { draft ->
        mapOf(
            "name" to draft.name,
            "address" to draft.address,
            "port" to draft.port,
            "uuid" to draft.uuid,
            "encryption" to draft.encryption,
            "flow" to draft.flow,
            "outboundProtocol" to draft.outboundProtocol.name,
            "transport" to draft.transport,
            "security" to draft.security,
            "host" to draft.host,
            "path" to draft.path,
            "xhttpMode" to draft.xhttpMode.name,
            "grpcServiceName" to draft.grpcServiceName,
            "grpcAuthority" to draft.grpcAuthority,
            "sni" to draft.sni,
            "fingerprint" to draft.fingerprint.name,
            "realityPublicKey" to draft.realityPublicKey,
            "realityShortId" to draft.realityShortId,
            "alpn" to draft.alpn,
            "allowInsecure" to draft.allowInsecure,
            "minTlsVersion" to draft.minTlsVersion?.name,
            "maxTlsVersion" to draft.maxTlsVersion?.name,
            "muxEnabled" to draft.muxEnabled,
            "xudpEnabled" to draft.xudpEnabled,
            "ssMethod" to draft.ssMethod,
            "ssPassword" to draft.ssPassword,
            "socks5Username" to draft.socks5Username,
            "socks5Password" to draft.socks5Password,
            "naiveUsername" to draft.naiveUsername,
            "naivePassword" to draft.naivePassword,
            "naiveProtocol" to draft.naiveProtocol.name,
            "trojanPassword" to draft.trojanPassword
        )
    },
    restore = { values ->
        ProxyConfigurationDraft(
            name = values["name"] as String,
            address = values["address"] as String,
            port = values["port"] as String,
            uuid = values["uuid"] as String,
            encryption = values["encryption"] as String,
            flow = values["flow"] as String,
            outboundProtocol = OutboundProtocol.valueOf(values["outboundProtocol"] as String),
            transport = values["transport"] as String,
            security = values["security"] as String,
            host = values["host"] as String,
            path = values["path"] as String,
            xhttpMode = XHttpMode.valueOf(values["xhttpMode"] as String),
            grpcServiceName = values["grpcServiceName"] as String,
            grpcAuthority = values["grpcAuthority"] as String,
            sni = values["sni"] as String,
            fingerprint = TlsFingerprint.valueOf(values["fingerprint"] as String),
            realityPublicKey = values["realityPublicKey"] as String,
            realityShortId = values["realityShortId"] as String,
            alpn = values["alpn"] as String,
            allowInsecure = values["allowInsecure"] as Boolean,
            minTlsVersion = (values["minTlsVersion"] as String?)?.let(TlsVersion::valueOf),
            maxTlsVersion = (values["maxTlsVersion"] as String?)?.let(TlsVersion::valueOf),
            muxEnabled = values["muxEnabled"] as Boolean,
            xudpEnabled = values["xudpEnabled"] as Boolean,
            ssMethod = values["ssMethod"] as String,
            ssPassword = values["ssPassword"] as String,
            socks5Username = values["socks5Username"] as String,
            socks5Password = values["socks5Password"] as String,
            naiveUsername = values["naiveUsername"] as String,
            naivePassword = values["naivePassword"] as String,
            naiveProtocol = NaiveProtocol.valueOf(values["naiveProtocol"] as String),
            trojanPassword = values["trojanPassword"] as String
        )
    }
)
