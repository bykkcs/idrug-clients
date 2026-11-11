package pw.idrug.connections.support

import java.io.IOException
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Test

class SupportStateTransitionsTest {
    private fun ticket(status: String = "open", id: Long = 1) = SupportTicket(id, status, "connection", "2026-10-24T12:00:00Z")
    private fun reply(id: Long = 2) = SupportMessage(id, "operator", "reply", "2026-10-24T12:00:00Z")

    @Test fun guestCredentialExpiryPreservesUnsentTextButNotPriorHistory() {
        val old = SupportUiState(ticket = ticket(), draft = "My message", sending = true,
            destination = SupportDestination.ACTIVE)
        val next = supportStateAfterSessionChange("guest-old", "guest-new", old)
        assertEquals("My message", next.draft)
        assertEquals(SupportDestination.DRAFT, next.destination)
        assertFalse(next.sending)
        assertFalse(next.conversationLoaded)
        assertNull(next.ticket)
    }

    @Test fun realAccountChangeNeverCopiesPrivateDraftOrHistory() {
        val old = SupportUiState(ticket = ticket(), draft = "private", archivedTicket = ticket("closed"))
        listOf("account-old" to "account-new", "account-old" to "guest-new", "guest-old" to "account-new").forEach { (oldSession, newSession) ->
            val next = supportStateAfterSessionChange(oldSession, newSession, old)
            assertEquals("", next.draft)
            assertNull(next.ticket)
            assertNull(next.archivedTicket)
            assertEquals(SupportDestination.TOPICS, next.destination)
        }
    }

    @Test fun nextAndDraftDoNotWaitForInitialConversationLookup() {
        val next = SupportUiState(loading = true, conversationLoaded = false).beginConversation()
        assertEquals(SupportDestination.DRAFT, next.destination)
        assertNull(next.displayedTicket)
        assertTrue(next.loading)
    }

    @Test fun delayedActiveLookupJoinsExistingChatWithoutDiscardingDraft() {
        val drafting = SupportUiState().beginConversation().copy(draft = "Already typing", category = "payment")
        val updated = drafting.withConversation(ticket())
        assertEquals(SupportDestination.ACTIVE, updated.destination)
        assertEquals(ticket(), updated.displayedTicket)
        assertEquals("Already typing", updated.draft)
    }

    @Test fun activeReplyPublishesWithoutAnyArchiveResponse() {
        val state = SupportUiState(ticket = ticket(), archived = listOf(ticket("closed", 3)),
            destination = SupportDestination.ACTIVE, archiveLoading = true, archiveError = SupportError.LOAD)
        val updated = state.withConversation(ticket().copy(messages = listOf(reply())))
        assertEquals(listOf(reply()), updated.ticket!!.messages)
        assertEquals(state.archived, updated.archived)
        assertFalse(updated.loading)
        assertTrue(updated.archiveLoading)
        assertEquals(SupportError.LOAD, updated.archiveError)
    }

    @Test fun archiveResolvesAdministratorClosedDialogWithoutReplacingAnotherSelectedArchive() {
        val closed = ticket("closed").copy(messages = listOf(reply()))
        val other = ticket("closed", 4)
        val updated = SupportUiState(ticket = ticket(), destination = SupportDestination.ARCHIVED, archivedTicket = other)
            .withConversation(null).withArchive(listOf(closed, other))
        assertEquals(closed, updated.ticket)
        assertEquals(other, updated.displayedTicket)
        assertEquals(SupportDestination.ARCHIVED, updated.destination)
        assertTrue(updated.recentlyClosed)
        assertFalse(updated.conversationMissing)
    }

    @Test fun archiveContainsOnlyResolvedTicketsIncludingJustClosedConversation() {
        val closed = ticket("closed", 3)
        val state = SupportUiState(ticket = closed, archived = listOf(ticket(id = 8)))
        val updated = state.withArchive(listOf(ticket(), ticket("closed", 4)))
        assertEquals(setOf(3L, 4L), updated.archived.map { it.id }.toSet())
        assertTrue(updated.archived.all { !it.open })
        assertTrue(updated.archiveLoaded)
    }

    @Test fun archiveRequestDoesNotConsumeActiveLoadingOrErrorState() {
        val updated = SupportUiState(loading = true, error = SupportError.SEND_UNCERTAIN,
            archiveLoading = true, archiveError = SupportError.LOAD).withArchive(emptyList())
        assertTrue(updated.loading)
        assertEquals(SupportError.SEND_UNCERTAIN, updated.error)
        assertFalse(updated.archiveLoading)
        assertNull(updated.archiveError)
    }

    @Test fun pollingAnActiveChatCannotReplaceSelectedArchivedChat() {
        val archived = ticket("closed", 4)
        val state = SupportUiState(destination = SupportDestination.ARCHIVE, archived = listOf(archived))
            .selectArchived(archived)
        val updated = state.withConversation(ticket().copy(messages = listOf(reply())))
        assertEquals(SupportDestination.ARCHIVED, updated.destination)
        assertEquals(archived, updated.displayedTicket)
        assertEquals(listOf(reply()), updated.ticket!!.messages)
    }

    @Test fun initialCurrentChatResponseCannotNavigateAwayFromArchiveList() {
        val updated = SupportUiState(destination = SupportDestination.ARCHIVE).withConversation(ticket())
        assertEquals(SupportDestination.ARCHIVE, updated.destination)
        assertNull(updated.displayedTicket)
    }

    @Test fun archivedChatBackReturnsToArchiveThenTopics() {
        val archived = ticket("closed", 4)
        val state = SupportUiState(destination = SupportDestination.ARCHIVE, archived = listOf(archived))
            .selectArchived(archived)
        assertEquals(archived, state.displayedTicket)
        val list = state.backInSupport()
        assertEquals(SupportDestination.ARCHIVE, list.destination)
        assertEquals(state.archived, list.archived)
        assertNull(list.displayedTicket)
        assertEquals(SupportDestination.TOPICS, list.backInSupport().destination)
    }

    @Test fun activeTicketsCannotBeOpenedAsResolvedArchive() {
        val list = SupportUiState(destination = SupportDestination.ARCHIVE)
        assertEquals(list, list.selectArchived(ticket()))
        val topics = SupportUiState()
        assertEquals(topics, topics.selectArchived(ticket("closed")))
    }

    @Test fun backFromActiveKeepsConversationAndDraftForContinue() {
        val active = SupportUiState(destination = SupportDestination.ACTIVE, ticket = ticket(),
            conversationLoaded = true, draft = "unsent")
        val topics = active.backInSupport().withConversation(ticket())
        assertEquals(SupportDestination.TOPICS, topics.destination)
        assertEquals(ticket(), topics.ticket)
        assertEquals("unsent", topics.draft)
        assertEquals(SupportDestination.ACTIVE, topics.beginConversation().destination)
    }

    @Test fun backFromResolvedChatAllowsNewDraftAndPreservesArchive() {
        val active = SupportUiState(destination = SupportDestination.ACTIVE, ticket = ticket(), conversationLoaded = true)
        val resolved = active.withConversation(ticket("closed"))
        assertEquals(SupportDestination.ACTIVE, resolved.destination)
        assertFalse(resolved.displayedTicket!!.open)
        val topics = resolved.backInSupport()
        assertNull(topics.ticket)
        assertEquals(listOf(ticket("closed")), topics.archived)
        assertEquals(SupportDestination.DRAFT, topics.beginConversation().destination)
    }

    @Test fun archiveRefreshNeverErasesSelectedConversationMessages() {
        val closed = ticket("closed").copy(messages = listOf(reply()))
        val selected = SupportUiState(destination = SupportDestination.ARCHIVE, archived = listOf(closed))
            .selectArchived(closed)
        val refreshed = selected.withArchive(listOf(closed.copy(messages = emptyList())))
        assertEquals(listOf(reply()), refreshed.displayedTicket!!.messages)
        assertEquals(listOf(reply()), refreshed.archived.single().messages)
        assertEquals(closed, selected.withArchive(emptyList()).displayedTicket)
    }

    @Test fun emptyInitialConversationDoesNotRequireBackgroundArchiveFetch() {
        val loaded = SupportUiState().withConversation(null)
        assertTrue(loaded.conversationLoaded)
        assertFalse(loaded.conversationMissing)
        assertFalse(loaded.archiveLoaded)
    }

    @Test fun initialSendLookupFindsExistingChatBeforeLegacyTicketCreation() = runBlocking {
        var reads = 0
        val target = resolveSupportSendTarget(SupportUiState().beginConversation()) { reads++; ticket() }
        assertEquals(1, reads)
        assertEquals(ticket(), target)
    }

    @Test fun successfulEmptyLookupAllowsFirstMessageToCreateConversation() = runBlocking {
        var reads = 0
        val target = resolveSupportSendTarget(SupportUiState().beginConversation()) { reads++; null }
        assertEquals(1, reads)
        assertNull(target)
    }

    @Test fun failedLookupNeverFallsThroughToCreatingDuplicateConversation() = runBlocking {
        var postWouldRun = false
        try {
            resolveSupportSendTarget(SupportUiState().beginConversation()) { throw IOException("offline") }
            postWouldRun = true
        } catch (_: IOException) {
            // The ViewModel only calls repository.send after a successful lookup.
        }
        assertFalse(postWouldRun)
    }

    @Test fun knownActiveChatDoesNotAddSerialLookupForEveryMessage() = runBlocking {
        val target = resolveSupportSendTarget(SupportUiState(ticket = ticket(), conversationLoaded = true)) {
            error("Unexpected serial GET")
        }
        assertEquals(ticket(), target)
    }
}
