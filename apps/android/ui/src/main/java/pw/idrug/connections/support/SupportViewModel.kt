package pw.idrug.connections.support

import android.app.Application
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch


enum class SupportError { LOAD, PREPARE_SEND, SEND_UNCERTAIN, AUTH, RATE_LIMIT, CLOSE }

enum class SupportDestination { TOPICS, DRAFT, ACTIVE, ARCHIVE, ARCHIVED }

data class SupportUiState(
    val ticket: SupportTicket? = null,
    val archived: List<SupportTicket> = emptyList(),
    val draft: String = "",
    val category: String = "connection",
    val destination: SupportDestination = SupportDestination.TOPICS,
    val archivedTicket: SupportTicket? = null,
    val conversationLoaded: Boolean = false,
    val conversationMissing: Boolean = false,
    val archiveLoading: Boolean = false,
    val archiveLoaded: Boolean = false,
    val archiveError: SupportError? = null,
    val loading: Boolean = true,
    val sending: Boolean = false,
    val recentlyClosed: Boolean = false,
    val error: SupportError? = null,
) {
    val displayedTicket: SupportTicket?
        get() = when (destination) {
            SupportDestination.ACTIVE -> ticket
            SupportDestination.ARCHIVED -> archivedTicket
            else -> null
        }
    val chatVisible: Boolean
        get() = destination in setOf(SupportDestination.DRAFT, SupportDestination.ACTIVE, SupportDestination.ARCHIVED)
}

class SupportViewModel(app: Application) : AndroidViewModel(app) {
    private val repository = SupportRepository(app, pw.idrug.connections.Application.getHttpClient())
    private var session: String = ""
    private var generation = 0L
    private var visible = false
    private var readJob: Job? = null
    private var writeJob: Job? = null
    private var archiveJob: Job? = null
    private val mutable = MutableStateFlow(SupportUiState())
    val state = mutable.asStateFlow()

    fun open() {
        visible = true
        if (session != repository.session()) {
            readJob?.cancel()
            writeJob?.cancel()
            generation++
            archiveJob?.cancel()
            val nextSession = repository.session()
            mutable.value = supportStateAfterSessionChange(session, nextSession, mutable.value)
            session = nextSession
        }
        refresh()
        if (mutable.value.destination == SupportDestination.ARCHIVE) refreshArchive(session, generation)
    }

    fun pause() {
        visible = false
        readJob?.cancel()
        readJob = null
        archiveJob?.cancel()
        archiveJob = null
        mutable.update { it.copy(loading = false, archiveLoading = false) }
    }

    fun draft(value: String) {
        if (!mutable.value.sending) mutable.update { it.copy(draft = value.take(8000)) }
    }

    fun category(value: String) {
        if (value in setOf("connection", "payment", "devices", "account", "other")) {
            if (!mutable.value.sending && mutable.value.destination == SupportDestination.TOPICS && mutable.value.ticket?.open != true) {
                mutable.update { it.copy(category = value) }
            }
        }
    }

    fun continueToChat() {
        if (!mutable.value.sending) mutable.update { it.beginConversation() }
    }

    fun back() {
        if (!mutable.value.sending) {
            mutable.update { it.backInSupport() }
            if (mutable.value.destination == SupportDestination.TOPICS) refresh(silent = true)
        }
    }

    fun openArchive() {
        if (mutable.value.sending) return
        if (session != repository.session()) open()
        mutable.update { it.copy(destination = SupportDestination.ARCHIVE) }
        refreshArchive(session, generation)
    }

    fun openArchived(ticket: SupportTicket) {
        if (!mutable.value.sending) mutable.update { it.selectArchived(ticket) }
    }

    fun refresh(silent: Boolean = false) {
        if (!visible) return
        if (session != repository.session()) {
            open()
            return
        }
        if (mutable.value.error == SupportError.AUTH) return
        if (readJob?.isActive == true || mutable.value.sending) return
        val auth = session
        val revision = generation
        readJob = viewModelScope.launch {
            if (!silent) mutable.update { it.copy(loading = true) }
            try {
                val incoming = repository.conversation(auth)
                if (revision != generation) return@launch
                mutable.update { it.withConversation(incoming) }
                // Archive latency/failure must not gate active replies or the next active poll.
                // Only reconcile a previously known open chat disappearing from /conversation.
                // Browsing topics or an empty inbox does not fetch the entire archive every poll.
                if (mutable.value.conversationMissing) refreshArchive(auth, revision)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: SupportHttpException) {
                if (revision == generation) mutable.update {
                    it.copy(
                        loading = false,
                        error = when (error.status) {
                            401, 403 -> SupportError.AUTH
                            429 -> SupportError.RATE_LIMIT
                            else -> SupportError.LOAD
                        },
                    )
                }
            } catch (_: Exception) {
                if (revision == generation) mutable.update { it.copy(loading = false, error = SupportError.LOAD) }
            }
        }
    }

    private fun refreshArchive(auth: String, revision: Long) {
        if (archiveJob?.isActive == true) return
        archiveJob = viewModelScope.launch {
            mutable.update { it.copy(archiveLoading = true, archiveError = null) }
            try {
                val history = repository.tickets(auth)
                if (revision == generation) mutable.update { it.withArchive(history) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // Preserve both the last good archive and an independently updated conversation.
                if (revision == generation) mutable.update { it.copy(archiveError = SupportError.LOAD) }
            } finally {
                if (revision == generation) mutable.update { it.copy(archiveLoading = false) }
            }
        }
    }

    fun send() {
        val before = mutable.value
        if (before.sending || !validSupportMessage(before.draft) ||
            before.destination !in setOf(SupportDestination.DRAFT, SupportDestination.ACTIVE) ||
            (before.destination == SupportDestination.ACTIVE && before.ticket?.open != true)
        ) return
        val auth = session
        val message = before.draft.trim()
        val category = before.category
        val revision = ++generation
        readJob?.cancel()
        archiveJob?.cancel()
        writeJob?.cancel()
        writeJob = viewModelScope.launch {
            mutable.update { it.copy(sending = true, archiveLoading = false, error = null) }
            var sendAttempted = false
            try {
                // Navigation and drafting do not wait for the first GET. Sending does: never
                // turn an unknown active conversation into a second legacy /tickets POST.
                val current = resolveSupportSendTarget(before) { repository.conversation(auth) }
                if (revision != generation) return@launch
                mutable.update { it.withConversation(current) }
                sendAttempted = true
                val updated = repository.send(auth, current, current?.category ?: category, message)
                if (revision == generation) mutable.update {
                    it.copy(
                        ticket = if (current?.id == updated.id) mergeSupportTicket(current, updated) else updated,
                        draft = "",
                        destination = SupportDestination.ACTIVE,
                        conversationLoaded = true,
                        conversationMissing = false,
                        sending = false,
                        loading = false,
                        recentlyClosed = false,
                        error = null,
                    )
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: SupportHttpException) {
                if (revision == generation) mutable.update {
                    it.copy(
                        sending = false,
                        draft = message,
                        error = when (error.status) {
                            401, 403 -> SupportError.AUTH
                            429 -> SupportError.RATE_LIMIT
                            else -> if (sendAttempted) SupportError.SEND_UNCERTAIN else SupportError.PREPARE_SEND
                        },
                    )
                }
            } catch (_: Exception) {
                if (revision == generation) mutable.update {
                    it.copy(sending = false, draft = message,
                        error = if (sendAttempted) SupportError.SEND_UNCERTAIN else SupportError.PREPARE_SEND)
                }
            } finally {
                if (revision == generation) mutable.update { it.copy(sending = false, loading = false) }
            }
        }
    }

    fun closeConversation() {
        val current = mutable.value.ticket ?: return
        if (mutable.value.sending || !current.open || mutable.value.destination != SupportDestination.ACTIVE) return
        val auth = session
        val revision = ++generation
        readJob?.cancel()
        archiveJob?.cancel()
        writeJob?.cancel()
        writeJob = viewModelScope.launch {
            mutable.update { it.copy(sending = true, archiveLoading = false, error = null) }
            try {
                repository.close(auth, current)
                if (revision == generation) mutable.update {
                    it.withConversation(current.copy(status = "closed")).copy(
                        sending = false,
                        draft = "",
                        conversationMissing = false,
                        recentlyClosed = true,
                        error = null,
                    )
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: SupportHttpException) {
                if (revision == generation) mutable.update {
                    it.copy(
                        sending = false,
                        error = when (error.status) {
                            401, 403 -> SupportError.AUTH
                            429 -> SupportError.RATE_LIMIT
                            else -> SupportError.CLOSE
                        },
                    )
                }
            } catch (_: Exception) {
                if (revision == generation) mutable.update { it.copy(sending = false, error = SupportError.CLOSE) }
            } finally {
                if (revision == generation) mutable.update { it.copy(sending = false, loading = false) }
            }
        }
    }
}
