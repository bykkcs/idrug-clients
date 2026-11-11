package pw.idrug.connections.support

import org.junit.Assert.*
import org.junit.Test

class SupportContractTest {
    private val raw = """{"id":12,"status":"open","category":"connection","updated_at":"2026-09-22T10:00:00+00:00","diagnostics":{"ignored":true},"messages":[{"id":21,"sender":"client","body":"Помогите","created_at":"2026-09-22T09:59:00+00:00"}]}"""
    @Test fun `parses deployed API including extra diagnostics without displaying them`() {
        val tickets = parseSupportTickets("""{"tickets":[$raw]}""")
        assertEquals(12L, tickets.single().id)
        assertTrue(tickets.single().messages.single().fromClient)
        assertTrue(tickets.single().open)
    }
    @Test fun `incremental replies preserve history deduplicate and update status`() {
        val previous = parseSupportTicket(raw)
        val reply = SupportMessage(22, "admin", "Ответ", "2026-09-22T10:01:00+00:00")
        val update = previous.copy(status = "closed", messages = listOf(reply, previous.messages.single()))
        val result = mergeSupportTicket(previous, update)
        assertEquals(listOf(21L, 22L), result.messages.map { it.id })
        assertFalse(result.open)
        assertFalse(result.messages.last().fromClient)
    }
    @Test fun `empty poll keeps previous messages`() {
        val previous = parseSupportTicket(raw)
        assertEquals(previous.messages, mergeSupportTicket(previous, previous.copy(messages = emptyList())).messages)
    }
    @Test(expected = IllegalArgumentException::class)
    fun `cannot merge another conversation`() {
        val previous = parseSupportTicket(raw)
        mergeSupportTicket(previous, previous.copy(id = 99))
    }
    @Test fun `message length follows server unicode code point limit`() {
        assertFalse(validSupportMessage(" \n "))
        assertTrue(validSupportMessage("я".repeat(4000)))
        assertFalse(validSupportMessage("я".repeat(4001)))
        assertTrue(validSupportMessage("😀".repeat(4000)))
        assertFalse(validSupportMessage("😀".repeat(4001)))
    }
    @Test fun `legacy bot user messages belong to client`() {
        assertTrue(SupportMessage(1, "user", "text", "date").fromClient)
    }
    @Test fun `conversation envelope exposes the single active dialog`() {
        assertEquals(12L, parseSupportConversation("""{"conversation":$raw}""")?.id)
        assertNull(parseSupportConversation("""{"conversation":null}"""))
    }
    @Test fun `duplicate message ids from server cannot crash lazy list keys`() {
        val duplicate = """{"tickets":[{"id":12,"status":"open","category":"connection","updated_at":"2026-09-22T10:00:00+00:00","messages":[{"id":21,"sender":"client","body":"one","created_at":"x"},{"id":21,"sender":"operator","body":"two","created_at":"y"}]}]}"""
        val messages = parseSupportTickets(duplicate).single().messages
        assertEquals(1, messages.size)
        assertEquals(21L, messages.single().id)
    }
    @Test fun `guest session contract is purpose scoped and parseable`() {
        val credential = parseGuestSession(
            """{"guest_id":"guest-12345678901234567890123456789012","token":"signed.jwt.value","expires_at":"2026-12-25T00:00:00Z"}"""
        )
        assertEquals("guest-12345678901234567890123456789012", credential.guestId)
        assertEquals("signed.jwt.value", credential.token)
    }
    @Test(expected = IllegalArgumentException::class)
    fun `guest session cannot use a short client selected id`() {
        parseGuestSession("""{"guest_id":"guest-legacy","token":"token","expires_at":"later"}""")
    }
}
