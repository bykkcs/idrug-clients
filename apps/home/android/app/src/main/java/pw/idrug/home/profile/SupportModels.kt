package pw.idrug.home

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.io.IOException

@Serializable
data class SupportMessage(
    val id: Long,
    val sender: String,
    val body: String,
    @SerialName("created_at") val createdAt: String,
) {
    val fromClient: Boolean get() = sender == "client" || sender == "user"
}

@Serializable
data class SupportTicket(
    val id: Long,
    val status: String,
    val category: String,
    @SerialName("updated_at") val updatedAt: String,
    val messages: List<SupportMessage> = emptyList(),
) {
    val open: Boolean get() = status == "open"
}

@Serializable
private data class TicketList(val tickets: List<SupportTicket>)



class SupportHttpException(val status: Int) : IOException("Support request failed ($status)")

internal val supportJson = Json { ignoreUnknownKeys = true }

private fun normalizeSupportTicket(ticket: SupportTicket): SupportTicket {
    require(ticket.id > 0 && ticket.messages.all { message -> message.id > 0 })
    return ticket.copy(
        messages = ticket.messages
            .associateBy { it.id }
            .values
            .sortedBy { it.id },
    )
}

internal fun parseSupportTickets(raw: String): List<SupportTicket> =
    supportJson.decodeFromString<TicketList>(raw).tickets
        .map(::normalizeSupportTicket)
        .associateBy { it.id }
        .values
        .sortedByDescending { it.updatedAt }

internal fun parseSupportTicket(raw: String): SupportTicket =
    normalizeSupportTicket(supportJson.decodeFromString<SupportTicket>(raw))



internal fun mergeSupportTicket(previous: SupportTicket, update: SupportTicket): SupportTicket {
    require(previous.id == update.id)
    return normalizeSupportTicket(update.copy(messages = previous.messages + update.messages))
}

internal fun validSupportMessage(text: String): Boolean = text.trim().let {
    it.isNotEmpty() && it.codePointCount(0, it.length) <= 4000
}

internal class SupportGuestSessionExpiredException : IOException("Support guest credential expired")
