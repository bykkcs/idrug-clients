package pw.idrug.home

import java.io.IOException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext

/** Bind a conversation to the same login for both the request and its response. */
internal class SupportRepository(private val api: AccountApi = AccountApi()) {
    private val request = Mutex()
    fun session(): String = (if (AccountSession.current() == null) "guest-" else "account-") + AccountSession.generation()

    private suspend fun <T> call(expected: String, work: (String?) -> T): T = withContext(Dispatchers.IO) {
        request.withLock {
            val token = AccountSession.current()
            if (session() != expected) throw CancellationException("Session changed")
            val result = try {
                work(token)
            } catch (e: AccountApi.Unavailable) {
                throw SupportHttpException(e.status)
            } catch (_: AccountApi.Expired) {
                throw SupportHttpException(401)
            }
            if (session() != expected) throw CancellationException("Session changed")
            result
        }
    }

    suspend fun conversation(session: String): SupportTicket? = call(session) { token ->
        api.conversation(token)?.let { parseSupportTicket(it.toString()) }
    }

    suspend fun tickets(session: String): List<SupportTicket> = call(session) { token ->
        parseSupportTickets(api.tickets(token).toString())
    }

    suspend fun send(session: String, current: SupportTicket?, category: String, message: String): SupportTicket =
        call(session) { token ->
            require(validSupportMessage(message) && (current == null || current.open))
            val ticket = parseSupportTicket(api.message(token, category, message).toString())
            if (current != null && current.id != ticket.id) throw IOException()
            ticket
        }

    suspend fun close(session: String, current: SupportTicket) = call(session) { token ->
        require(current.open)
        api.closeChat(token)
    }
}

internal data class ReferralMember(val name: String, val status: String, val commissionKopecks: Long)
internal data class ReferralSnapshot(
    val url: String, val count: Int, val balanceKopecks: Long, val earnedKopecks: Long,
    val commissionPercent: Int, val paidCount: Int, val monthlyPriceRub: Int,
    val withdrawalsAvailable: Boolean, val members: List<ReferralMember>
)

internal class ReferralRepository(private val api: AccountApi = AccountApi()) {
    suspend fun load(): ReferralSnapshot = withContext(Dispatchers.IO) {
        val token = AccountSession.current() ?: throw IOException()
        val root = api.referrals(token)
        if (AccountSession.current() != token) throw CancellationException("Session changed")
        val members = root.optJSONArray("referrals")
        ReferralSnapshot(root.getString("url"), root.getInt("referrals_count"), root.getLong("balance_kopecks"),
            root.getLong("earned_kopecks"), root.getInt("commission_percent"),
            root.optInt("paid_referrals_count"), root.optInt("example_monthly_price_rub"),
            root.optBoolean("withdrawals_available"),
            List(minOf(members?.length() ?: 0, 50)) { index ->
                val member = members!!.getJSONObject(index)
                ReferralMember(member.getString("name"), member.getString("status"), member.optLong("commission_kopecks"))
            })
    }
}
