@file:OptIn(
    androidx.compose.material3.ExperimentalMaterial3Api::class,
    androidx.compose.material3.ExperimentalMaterial3ExpressiveApi::class
)

package pw.idrug.connections.home

import androidx.activity.compose.PredictiveBackHandler
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.rounded.Archive
import androidx.compose.material.icons.automirrored.rounded.KeyboardArrowRight
import androidx.compose.material.icons.rounded.AccountCircle
import androidx.compose.material.icons.rounded.CheckCircle
import androidx.compose.material.icons.rounded.Devices
import androidx.compose.material.icons.rounded.Link
import androidx.compose.material.icons.rounded.Payment
import androidx.compose.material.icons.rounded.SupportAgent
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.LiveRegionMode
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.liveRegion
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LocalLifecycleOwner
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.repeatOnLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import kotlinx.coroutines.delay
import pw.idrug.connections.R
import pw.idrug.connections.support.SupportDestination
import pw.idrug.connections.support.SupportError
import pw.idrug.connections.support.SupportMessage
import pw.idrug.connections.support.SupportUiState
import pw.idrug.connections.support.SupportTicket
import pw.idrug.connections.support.SupportViewModel
import pw.idrug.connections.support.validSupportMessage
import pw.idrug.connections.ui.theme.IDrugSpacing

private val supportCategories = listOf("connection", "payment", "devices", "account", "other")

@Composable
internal fun SupportSheet(
    onDismiss: () -> Unit,
    model: SupportViewModel = viewModel(),
) {
    val state by model.state.collectAsStateWithLifecycle()
    val currentTicket = state.displayedTicket
    val lifecycle = LocalLifecycleOwner.current.lifecycle
    var closeConfirmation by remember { mutableStateOf(false) }
    var discardConfirmation by remember { mutableStateOf(false) }
    var pendingDismiss by remember { mutableStateOf<(() -> Unit)?>(null) }
    val topicsListState = rememberLazyListState()
    val archiveListState = rememberLazyListState()
    var predictiveBackProgress by remember { mutableFloatStateOf(0f) }
    val imeVisible = WindowInsets.ime.getBottom(LocalDensity.current) > 0
    val focusManager = LocalFocusManager.current
    val keyboard = LocalSoftwareKeyboardController.current
    val back = {
        focusManager.clearFocus()
        keyboard?.hide()
        model.back()
    }

    LaunchedEffect(model, lifecycle) {
        lifecycle.repeatOnLifecycle(Lifecycle.State.STARTED) {
            model.open()
            try {
                var idlePolls = 0
                var lastMessageCount = model.state.value.ticket?.messages?.size ?: -1
                while (true) {
                    val ticket = model.state.value.ticket
                    val waitMs = if (ticket == null) {
                        30_000L
                    } else {
                        when (idlePolls) {
                            0 -> 5_000L
                            1 -> 8_000L
                            2 -> 15_000L
                            else -> 30_000L
                        }
                    }
                    delay(waitMs)
                    model.refresh(silent = true)
                    val newCount = model.state.value.ticket?.messages?.size ?: -1
                    if (newCount != lastMessageCount) {
                        lastMessageCount = newCount
                        idlePolls = 0
                    } else {
                        idlePolls = (idlePolls + 1).coerceAtMost(3)
                    }
                }
            } finally {
                model.pause()
            }
        }
    }
    DisposableEffect(model) { onDispose { model.pause() } }

    ProfileSheetScaffold(
        title = when {
            state.destination == SupportDestination.ARCHIVE -> stringResource(R.string.support_archive)
            state.chatVisible -> stringResource(supportCategoryResource(currentTicket?.category ?: state.category))
            else -> stringResource(R.string.support_title)
        },
        subtitle = if (state.destination == SupportDestination.ARCHIVE) {
            stringResource(R.string.support_archive_subtitle)
        } else stringResource(
            when (currentTicket?.status) {
                "closed" -> R.string.support_resolved
                "open" -> R.string.support_live_dialog
                else -> R.string.support_live_ready
            },
        ),
        modifier = Modifier.graphicsLayer {
            translationX = 28.dp.toPx() * predictiveBackProgress
            scaleX = 1f - predictiveBackProgress * 0.025f
            scaleY = scaleX
            alpha = 1f - predictiveBackProgress * 0.08f
        },
        icon = if (state.destination == SupportDestination.TOPICS) Icons.Rounded.SupportAgent else null,
        fullHeight = true,
        onDismiss = onDismiss,
        interceptDismiss = { close ->
            if (!state.sending) {
                if (state.draft.isNotBlank()) {
                    pendingDismiss = close
                    discardConfirmation = true
                } else close()
            }
        },
        navigationIcon = if (state.destination != SupportDestination.TOPICS) {
            {
                IconButton(onClick = back, enabled = !state.sending) {
                    Icon(Icons.AutoMirrored.Rounded.ArrowBack, contentDescription = stringResource(R.string.support_back))
                }
            }
        } else null,
        actions = {
            if (state.destination == SupportDestination.ACTIVE && currentTicket?.open == true) {
                IconButton(onClick = { closeConfirmation = true }, enabled = !state.sending) {
                    Icon(Icons.Rounded.CheckCircle, contentDescription = stringResource(R.string.support_close))
                }
            }
        },
    ) {
        // This handler lives inside the dialog window. Back navigates within support;
        // at Topics Material's sheet retains its native predictive dismissal. The IME
        // gets first Back while visible, so editing never unexpectedly changes screens.
        PredictiveBackHandler(enabled = state.destination != SupportDestination.TOPICS &&
            !imeVisible && !closeConfirmation && !discardConfirmation) { progress ->
            var completed = false
            try {
                progress.collect { predictiveBackProgress = it.progress }
                completed = true
            } finally {
                predictiveBackProgress = 0f
                if (completed && !state.sending) back()
            }
        }
        // A fixed progress track does not steal header width or move messages when a
        // request starts. The archive and active conversation have independent loading.
        Box(Modifier.fillMaxWidth().height(2.dp)) {
            val loading = when (state.destination) {
                SupportDestination.ARCHIVE -> state.archiveLoading
                SupportDestination.ARCHIVED -> false
                else -> state.loading
            }
            if (loading) LinearProgressIndicator(modifier = Modifier.fillMaxWidth().height(2.dp))
        }
        if (state.destination == SupportDestination.ARCHIVE) {
            SupportArchiveBody(
                state = state,
                onArchived = model::openArchived,
                onRetry = model::openArchive,
                listState = archiveListState,
                modifier = Modifier.weight(1f).fillMaxWidth(),
            )
        } else {
            SupportConversationBody(
                state = state,
                onCategory = model::category,
                topicsListState = topicsListState,
                modifier = Modifier.weight(1f).fillMaxWidth(),
            )
        }
        when {
            currentTicket?.status == "closed" -> Unit
            state.chatVisible -> SupportComposer(state, model::draft, model::send)
            state.destination == SupportDestination.TOPICS -> Column(
                modifier = Modifier.fillMaxWidth().padding(IDrugSpacing.md),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
            ) {
                Button(
                    onClick = model::continueToChat,
                    enabled = !state.sending,
                    modifier = Modifier.fillMaxWidth(),
                    contentPadding = PaddingValues(IDrugSpacing.md),
                ) { Text(stringResource(if (state.ticket?.open == true) R.string.support_continue_dialog else R.string.support_next)) }
                OutlinedButton(
                    onClick = model::openArchive,
                    enabled = !state.sending,
                    modifier = Modifier.fillMaxWidth(),
                    contentPadding = PaddingValues(IDrugSpacing.sm),
                ) {
                    Icon(Icons.Rounded.Archive, contentDescription = null, modifier = Modifier.size(20.dp))
                    Text(stringResource(R.string.support_archive), Modifier.padding(start = IDrugSpacing.xs))
                }
            }
        }
    }

    if (closeConfirmation) {
        AlertDialog(
            onDismissRequest = { closeConfirmation = false },
            icon = { Icon(Icons.Rounded.CheckCircle, contentDescription = null) },
            title = { Text(stringResource(R.string.support_close_dialog_title)) },
            text = { Text(stringResource(R.string.support_close_confirm)) },
            confirmButton = {
                TextButton(onClick = {
                    closeConfirmation = false
                    model.closeConversation()
                }) { Text(stringResource(R.string.support_close_dialog_action)) }
            },
            dismissButton = {
                TextButton(onClick = { closeConfirmation = false }) {
                    Text(stringResource(R.string.cancel))
                }
            },
        )
    }

    if (discardConfirmation) {
        AlertDialog(
            onDismissRequest = {
                discardConfirmation = false
                pendingDismiss = null
            },
            title = { Text(stringResource(R.string.support_discard)) },
            confirmButton = {
                TextButton(onClick = {
                    discardConfirmation = false
                    model.draft("")
                    pendingDismiss?.invoke()
                    pendingDismiss = null
                }) { Text(stringResource(R.string.support_leave)) }
            },
            dismissButton = {
                TextButton(onClick = {
                    discardConfirmation = false
                    pendingDismiss = null
                }) {
                    Text(stringResource(R.string.cancel))
                }
            },
        )
    }
}

@Composable
private fun SupportConversationBody(
    state: SupportUiState,
    onCategory: (String) -> Unit,
    topicsListState: LazyListState,
    modifier: Modifier = Modifier,
) {
    val ticket = state.displayedTicket

    if (state.destination == SupportDestination.TOPICS) {
        LazyColumn(
            state = topicsListState,
            modifier = modifier,
            contentPadding = PaddingValues(
                start = IDrugSpacing.md,
                end = IDrugSpacing.md,
                top = IDrugSpacing.xs,
                bottom = IDrugSpacing.md,
            ),
            verticalArrangement = Arrangement.spacedBy(IDrugSpacing.md),
        ) {
            if (state.recentlyClosed) {
                item { SupportClosedNotice() }
            }
            item {
                Column(verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)) {
                    Text(
                        text = stringResource(R.string.support_empty),
                        style = MaterialTheme.typography.titleMedium,
                    )
                    Text(
                        text = stringResource(if (state.ticket?.open == true) R.string.support_existing_conversation else R.string.support_intro),
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
            item {
                if (state.ticket?.open == true) {
                    Surface(
                        modifier = Modifier.fillMaxWidth(),
                        color = MaterialTheme.colorScheme.secondaryContainer,
                        shape = MaterialTheme.shapes.large,
                    ) {
                        Column(Modifier.padding(IDrugSpacing.md), verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs)) {
                            Text(stringResource(supportCategoryResource(state.ticket.category)), style = MaterialTheme.typography.titleMedium)
                            Text(stringResource(R.string.support_live_dialog), style = MaterialTheme.typography.bodyMedium)
                        }
                    }
                } else {
                    SupportCategoryList(selected = state.category, enabled = !state.sending, onSelect = onCategory)
                }
            }
            item {
                Text(
                    text = stringResource(R.string.support_privacy),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
        return
    }

    if (ticket == null) {
        Box(
            modifier = modifier
                .padding(horizontal = IDrugSpacing.lg),
            contentAlignment = Alignment.Center,
        ) {
            Text(
                text = stringResource(R.string.support_chat_intro),
                style = MaterialTheme.typography.bodyLarge,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        return
    }

    val listState = rememberLazyListState()
    val messages = ticket.messages
    val lastMessageId = messages.lastOrNull()?.id ?: 0L
    var initializedTicketId by remember { mutableLongStateOf(-1L) }
    var previousMessageCount by remember { mutableIntStateOf(0) }
    var previousTicketStatus by remember { mutableStateOf<String?>(null) }
    var userFollowingLatest by remember { mutableStateOf(true) }

    LaunchedEffect(listState) {
        snapshotFlow {
            listState.isScrollInProgress to listState.canScrollForward
        }.collect { (scrolling, canScrollForward) ->
            if (scrolling) userFollowingLatest = !canScrollForward
        }
    }

    LaunchedEffect(ticket.id, lastMessageId, ticket.status) {
        if (messages.isEmpty()) {
            initializedTicketId = ticket.id
            previousMessageCount = 0
            if (ticket.status == "closed") listState.scrollToItem(0)
            previousTicketStatus = ticket.status
            return@LaunchedEffect
        }
        if (initializedTicketId != ticket.id) {
            listState.scrollToItem(if (ticket.status == "closed") 0 else messages.lastIndex)
            initializedTicketId = ticket.id
            userFollowingLatest = true
        } else if (ticket.status == "closed" && previousTicketStatus != "closed") {
            listState.animateScrollToItem(messages.size)
        } else if (
            messages.size > previousMessageCount &&
            (userFollowingLatest || messages.lastOrNull()?.fromClient == true)
        ) {
            listState.animateScrollToItem(messages.lastIndex)
        }
        previousMessageCount = messages.size
        previousTicketStatus = ticket.status
    }

    LazyColumn(
        state = listState,
        modifier = modifier,
        contentPadding = PaddingValues(
            start = IDrugSpacing.md,
            end = IDrugSpacing.md,
            top = IDrugSpacing.xs,
            bottom = IDrugSpacing.md,
        ),
        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
    ) {
        messages.forEach { message ->
            item(key = message.id) { SupportMessageBubble(message) }
        }
        if (ticket.status == "closed") {
            item(key = "resolved-${ticket.id}") { SupportResolvedNotice() }
        }
    }
}

/** Archive is a separate destination: only resolved conversations, never the active chat. */
@Composable
private fun SupportArchiveBody(
    state: SupportUiState,
    onArchived: (SupportTicket) -> Unit,
    onRetry: () -> Unit,
    listState: LazyListState,
    modifier: Modifier = Modifier,
) {
    LazyColumn(
        modifier = modifier,
        state = listState,
        contentPadding = PaddingValues(IDrugSpacing.md),
        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
    ) {
        if (state.archiveError != null) {
            item(key = "archive-error") {
                Surface(
                    modifier = Modifier.fillMaxWidth().semantics { liveRegion = LiveRegionMode.Polite },
                    color = MaterialTheme.colorScheme.errorContainer,
                    contentColor = MaterialTheme.colorScheme.onErrorContainer,
                    shape = MaterialTheme.shapes.large,
                ) {
                    Column(Modifier.padding(IDrugSpacing.md)) {
                        Text(stringResource(R.string.support_archive_error), style = MaterialTheme.typography.bodyMedium)
                        TextButton(onClick = onRetry, enabled = !state.archiveLoading) {
                            Text(stringResource(R.string.support_archive_retry))
                        }
                    }
                }
            }
        } else if (state.archived.isEmpty()) {
            item(key = "archive-empty") {
                Column(
                    modifier = Modifier.fillMaxWidth().padding(vertical = IDrugSpacing.lg),
                    verticalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
                    horizontalAlignment = Alignment.CenterHorizontally,
                ) {
                    Icon(Icons.Rounded.Archive, contentDescription = null, modifier = Modifier.size(40.dp),
                        tint = MaterialTheme.colorScheme.onSurfaceVariant)
                    Text(stringResource(if (state.archiveLoading || !state.archiveLoaded)
                        R.string.support_archive_loading else R.string.support_archive_empty),
                        style = MaterialTheme.typography.bodyLarge,
                        color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
        items(state.archived, key = { it.id }) { archived ->
            Surface(
                onClick = { onArchived(archived) },
                modifier = Modifier.fillMaxWidth(),
                color = MaterialTheme.colorScheme.surfaceContainerHigh,
                shape = MaterialTheme.shapes.large,
            ) {
                Row(
                    modifier = Modifier.padding(IDrugSpacing.md),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.sm),
                ) {
                    Icon(Icons.Rounded.CheckCircle, contentDescription = null,
                        tint = MaterialTheme.colorScheme.primary)
                    Column(Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs)) {
                        Text(stringResource(supportCategoryResource(archived.category)), style = MaterialTheme.typography.titleMedium)
                        Text(stringResource(R.string.support_ticket_number, archived.id),
                            style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                        if (archived.updatedAt.isNotBlank()) Text(supportTimestamp(archived.updatedAt),
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    }
                    Icon(Icons.AutoMirrored.Rounded.KeyboardArrowRight, contentDescription = null)
                }
            }
        }
    }
}

@Composable
private fun SupportResolvedNotice() {
    Surface(
        modifier = Modifier.fillMaxWidth().padding(vertical = IDrugSpacing.sm),
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.secondaryContainer,
        contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
    ) {
        Row(
            modifier = Modifier.padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.sm),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
        ) {
            Icon(Icons.Rounded.CheckCircle, contentDescription = null, modifier = Modifier.size(20.dp))
            Text(stringResource(R.string.support_resolved_notice), style = MaterialTheme.typography.bodyMedium)
        }
    }
}

@Composable
private fun SupportClosedNotice() {
    Surface(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = MaterialTheme.colorScheme.secondaryContainer,
        contentColor = MaterialTheme.colorScheme.onSecondaryContainer,
    ) {
        Row(
            modifier = Modifier.padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.sm),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
        ) {
            Icon(Icons.Rounded.CheckCircle, contentDescription = null, modifier = Modifier.size(20.dp))
            Text(
                text = stringResource(R.string.support_dialog_closed_ready),
                style = MaterialTheme.typography.bodyMedium,
            )
        }
    }
}

@Composable
private fun SupportCategoryList(
    selected: String,
    enabled: Boolean,
    onSelect: (String) -> Unit,
) {
    Column(Modifier.fillMaxWidth()) {
        Column {
            supportCategories.forEachIndexed { index, category ->
                val checked = selected == category
                val rowColor = if (checked) {
                    MaterialTheme.colorScheme.secondaryContainer
                } else {
                    MaterialTheme.colorScheme.surfaceContainer
                }
                val rowContentColor = if (checked) {
                    MaterialTheme.colorScheme.onSecondaryContainer
                } else {
                    MaterialTheme.colorScheme.onSurface
                }

                Surface(
                    shape = androidx.compose.material3.ListItemDefaults.segmentedShapes(
                        index = index, count = supportCategories.size
                    ).shape,
                    color = rowColor,
                    contentColor = rowContentColor,
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .selectable(
                                selected = checked,
                                enabled = enabled,
                                role = Role.RadioButton,
                                onClick = { onSelect(category) },
                            )
                            .padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.sm),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.md),
                    ) {
                        Surface(
                            modifier = Modifier.size(40.dp),
                            shape = MaterialTheme.shapes.large,
                            color = if (checked) MaterialTheme.colorScheme.secondary
                            else MaterialTheme.colorScheme.surfaceContainerHighest,
                            contentColor = if (checked) MaterialTheme.colorScheme.onSecondary
                            else MaterialTheme.colorScheme.onSurfaceVariant,
                        ) {
                            Box(contentAlignment = Alignment.Center) {
                                Icon(
                                    imageVector = supportCategoryIcon(category),
                                    contentDescription = null,
                                    modifier = Modifier.size(20.dp),
                                )
                            }
                        }
                        Column(
                            modifier = Modifier.weight(1f),
                            verticalArrangement = Arrangement.spacedBy(2.dp),
                        ) {
                            Text(
                                text = stringResource(supportCategoryResource(category)),
                                style = MaterialTheme.typography.titleSmall,
                                fontWeight = FontWeight.Medium,
                            )
                            Text(
                                text = stringResource(supportCategoryDescriptionResource(category)),
                                style = MaterialTheme.typography.bodySmall,
                                color = if (checked) rowContentColor.copy(alpha = 0.76f)
                                else MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                        RadioButton(
                            selected = checked,
                            onClick = null,
                            enabled = enabled,
                        )
                    }
                }

                if (index != supportCategories.lastIndex) {
                    GroupDivider(inset = true)
                }
            }
        }
    }
}

private fun supportCategoryIcon(category: String): ImageVector = when (category) {
    "connection" -> Icons.Rounded.Link
    "payment" -> Icons.Rounded.Payment
    "devices" -> Icons.Rounded.Devices
    "account" -> Icons.Rounded.AccountCircle
    else -> Icons.Rounded.SupportAgent
}

@Composable
private fun SupportMessageBubble(message: SupportMessage) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = if (message.fromClient) Arrangement.End else Arrangement.Start,
    ) {
        Surface(
            modifier = Modifier.widthIn(max = 520.dp),
            shape = MaterialTheme.shapes.extraLarge,
            color = if (message.fromClient) MaterialTheme.colorScheme.primaryContainer
            else MaterialTheme.colorScheme.surfaceContainerHigh,
            contentColor = if (message.fromClient) MaterialTheme.colorScheme.onPrimaryContainer
            else MaterialTheme.colorScheme.onSurface,
        ) {
            Column(
                modifier = Modifier.padding(horizontal = IDrugSpacing.md, vertical = IDrugSpacing.sm),
                verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xxs),
            ) {
                if (!message.fromClient) {
                    Text(
                        text = stringResource(R.string.support_operator),
                        style = MaterialTheme.typography.labelMedium,
                        fontWeight = FontWeight.SemiBold,
                        color = MaterialTheme.colorScheme.primary,
                    )
                }
                SelectionContainer {
                    Text(message.body, style = MaterialTheme.typography.bodyLarge)
                }
                Text(
                    text = supportTimestamp(message.createdAt),
                    style = MaterialTheme.typography.labelSmall,
                    color = if (message.fromClient) MaterialTheme.colorScheme.onPrimaryContainer.copy(alpha = 0.68f)
                    else MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}

@Composable
private fun SupportComposer(
    state: SupportUiState,
    onDraft: (String) -> Unit,
    onSend: () -> Unit,
) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = IDrugSpacing.md, end = IDrugSpacing.md, bottom = IDrugSpacing.sm),
        verticalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
    ) {
        state.error?.let { error ->
            Surface(
                modifier = Modifier
                    .fillMaxWidth()
                    .semantics { liveRegion = LiveRegionMode.Polite },
                shape = MaterialTheme.shapes.large,
                color = MaterialTheme.colorScheme.errorContainer,
                contentColor = MaterialTheme.colorScheme.onErrorContainer,
            ) {
                Text(
                    text = stringResource(error.textResource()),
                    modifier = Modifier.padding(IDrugSpacing.sm),
                    style = MaterialTheme.typography.bodyMedium,
                )
            }
        }

        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.Bottom,
            horizontalArrangement = Arrangement.spacedBy(IDrugSpacing.xs),
        ) {
            OutlinedTextField(
                value = state.draft,
                onValueChange = onDraft,
                modifier = Modifier.weight(1f),
                enabled = !state.sending && state.error != SupportError.AUTH,
                placeholder = { Text(stringResource(R.string.support_message_placeholder)) },
                minLines = 1,
                maxLines = 4,
                shape = MaterialTheme.shapes.extraLarge,
                isError = state.draft.isNotBlank() && !validSupportMessage(state.draft),
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                keyboardActions = KeyboardActions(onSend = { if (validSupportMessage(state.draft)) onSend() }),
                supportingText = if (state.draft.length > 3600) {
                    { Text("${state.draft.codePointCount(0, state.draft.length)} / 4000") }
                } else null,
            )
            FilledIconButton(
                onClick = onSend,
                enabled = !state.sending && state.error != SupportError.AUTH && validSupportMessage(state.draft),
                modifier = Modifier.size(56.dp),
            ) {
                if (state.sending) {
                    CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
                } else {
                    Icon(Icons.AutoMirrored.Rounded.Send, contentDescription = stringResource(R.string.support_send))
                }
            }
        }
    }
}

internal fun supportCategoryResource(category: String): Int = when (category) {
    "connection" -> R.string.support_category_connection
    "payment" -> R.string.support_category_payment
    "devices" -> R.string.support_category_devices
    "account" -> R.string.support_category_account
    else -> R.string.support_category_other
}

internal fun supportCategoryDescriptionResource(category: String): Int = when (category) {
    "connection" -> R.string.support_category_connection_hint
    "payment" -> R.string.support_category_payment_hint
    "devices" -> R.string.support_category_devices_hint
    "account" -> R.string.support_category_account_hint
    else -> R.string.support_category_other_hint
}

private fun SupportError.textResource(): Int = when (this) {
    SupportError.LOAD -> R.string.support_error_load
    SupportError.PREPARE_SEND -> R.string.support_error_prepare_send
    SupportError.SEND_UNCERTAIN -> R.string.support_error_send
    SupportError.AUTH -> R.string.support_error_auth
    SupportError.RATE_LIMIT -> R.string.support_error_rate
    SupportError.CLOSE -> R.string.support_error_close
}

private fun supportTimestamp(raw: String): String = runCatching {
    java.time.OffsetDateTime.parse(raw)
        .atZoneSameInstant(java.time.ZoneId.systemDefault())
        .format(java.time.format.DateTimeFormatter.ofPattern("dd MMM · HH:mm", java.util.Locale.getDefault()))
}.getOrDefault(raw.take(19).replace('T', ' '))
