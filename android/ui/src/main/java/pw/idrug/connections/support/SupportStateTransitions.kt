package pw.idrug.connections.support

internal fun supportStateAfterSessionChange(
    previousSession: String,
    nextSession: String,
    state: SupportUiState,
): SupportUiState = if (previousSession.startsWith("guest-") && nextSession.startsWith("guest-")) {
    // Credential replacement preserves unsent local work, never the old identity's history.
    SupportUiState(draft = state.draft, category = state.category,
        destination = if (state.draft.isNotBlank() || state.destination == SupportDestination.DRAFT)
            SupportDestination.DRAFT else SupportDestination.TOPICS)
} else SupportUiState()

internal fun SupportUiState.beginConversation(): SupportUiState =
    if (destination == SupportDestination.TOPICS) copy(
        destination = if (ticket?.open == true) SupportDestination.ACTIVE else SupportDestination.DRAFT,
    ) else this

internal fun SupportUiState.backInSupport(): SupportUiState = when (destination) {
    SupportDestination.TOPICS -> this
    SupportDestination.ARCHIVED -> copy(destination = SupportDestination.ARCHIVE, archivedTicket = null)
    SupportDestination.ACTIVE -> copy(destination = SupportDestination.TOPICS,
        ticket = ticket?.takeIf { it.open }, recentlyClosed = ticket?.open == false || recentlyClosed)
    SupportDestination.DRAFT, SupportDestination.ARCHIVE -> copy(destination = SupportDestination.TOPICS)
}

internal fun SupportUiState.selectArchived(selected: SupportTicket): SupportUiState =
    if (destination == SupportDestination.ARCHIVE && !selected.open)
        copy(destination = SupportDestination.ARCHIVED, archivedTicket = selected) else this

internal fun SupportUiState.withConversation(incoming: SupportTicket?): SupportUiState {
    val previous = ticket
    val updated = when {
        incoming != null && previous?.id == incoming.id -> mergeSupportTicket(previous, incoming)
        incoming != null -> incoming
        else -> previous
    }
    val closed = updated?.takeIf { !it.open }
    val nextDestination = when {
        incoming?.open != true -> destination
        destination == SupportDestination.DRAFT -> SupportDestination.ACTIVE
        destination == SupportDestination.TOPICS && !conversationLoaded -> SupportDestination.ACTIVE
        else -> destination
    }
    return copy(
        ticket = updated,
        destination = nextDestination,
        conversationLoaded = true,
        conversationMissing = incoming == null && previous?.open == true,
        archived = if (closed != null) mergeClosedSupportTickets(archived, listOf(closed)) else archived,
        recentlyClosed = recentlyClosed || (previous?.open == true && closed != null),
        loading = false,
        error = error?.takeIf { it == SupportError.SEND_UNCERTAIN },
    )
}

internal fun SupportUiState.withArchive(history: List<SupportTicket>): SupportUiState {
    val resolved = ticket?.takeIf { it.open && conversationMissing }
        ?.let { old -> history.firstOrNull { it.id == old.id && !it.open }?.let { mergeSupportTicket(old, it) } }
    val selected = archivedTicket?.let { old ->
        history.firstOrNull { it.id == old.id && !it.open }?.let { mergeSupportTicket(old, it) } ?: old
    }
    return copy(
        ticket = resolved ?: ticket,
        archivedTicket = selected,
        archived = mergeClosedSupportTickets(archived, history + listOfNotNull(resolved, ticket?.takeIf { !it.open })),
        archiveLoading = false,
        archiveLoaded = true,
        archiveError = null,
        conversationMissing = conversationMissing && resolved == null,
        recentlyClosed = recentlyClosed || resolved != null,
    )
}

private fun mergeClosedSupportTickets(old: List<SupportTicket>, incoming: List<SupportTicket>): List<SupportTicket> {
    val byId = old.filter { !it.open }.associateBy { it.id }.toMutableMap()
    incoming.filter { !it.open }.forEach { ticket ->
        byId[ticket.id] = byId[ticket.id]?.let { mergeSupportTicket(it, ticket) } ?: ticket
    }
    return byId.values.sortedByDescending { it.updatedAt }
}

/** Only a successful initial lookup proves that creating a new conversation is appropriate. */
internal suspend fun resolveSupportSendTarget(
    state: SupportUiState,
    loadConversation: suspend () -> SupportTicket?,
): SupportTicket? = if (!state.conversationLoaded || state.conversationMissing) {
    loadConversation()?.takeIf { it.open }
} else state.ticket?.takeIf { it.open }
