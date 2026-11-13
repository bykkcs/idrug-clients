package pw.idrug.connections.referral

import android.content.Context
import java.io.IOException
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.auth.SecureTokenStore
import pw.idrug.connections.network.readUtf8Limited
import pw.idrug.connections.network.withCancellableResponse

data class ReferralMember(val name: String, val status: String, val commissionKopecks: Long)
data class ReferralSnapshot(
    val url: String, val count: Int, val balanceKopecks: Long, val earnedKopecks: Long,
    val commissionPercent: Int, val paidCount: Int, val monthlyPriceRub: Int,
    val withdrawalsAvailable: Boolean, val members: List<ReferralMember>
)

class ReferralRepository(context: Context, httpClient: OkHttpClient) {
    private val tokens = SecureTokenStore(context.applicationContext)
    private val store = ReferralStore(context)
    private val client = httpClient.newBuilder().callTimeout(8, TimeUnit.SECONDS)
        .followRedirects(false).followSslRedirects(false).build()

    suspend fun claimPending() = withContext(Dispatchers.IO) {
        CLAIM_LOCK.withLock {
            val code = store.pending() ?: return@withLock
            val token = tokens.get() ?: return@withLock
            val body = JSONObject().put("code", code).toString()
                .toRequestBody("application/json".toMediaType())
            try {
                client.newCall(request("/api/v1/referrals/claim", token).post(body).build()).withCancellableResponse {
                    val raw = it.body.readUtf8Limited(64 * 1024)
                    currentCoroutineContext().ensureActive()
                    val accepted = it.isSuccessful && JSONObject(raw).optBoolean("ok")
                    // Network errors, expired sessions and 5xx retain the invitation.
                    if (tokens.get() == token && (accepted || it.code == 409)) store.acknowledge(code)
                }
            } catch (_: IOException) {
                currentCoroutineContext().ensureActive()
            } catch (_: org.json.JSONException) {
                // A malformed acknowledgement must not lose the invitation or block login.
                currentCoroutineContext().ensureActive()
            }
        }
    }

    suspend fun load(): ReferralSnapshot = withContext(Dispatchers.IO) {
        val token = tokens.get() ?: error("Authentication required")
        client.newCall(request("/api/v1/referrals", token).build()).withCancellableResponse {
            check(it.isSuccessful) { "Referral request failed" }
            val root = JSONObject(it.body.readUtf8Limited(256 * 1024))
            check(tokens.get() == token) { "Account changed" }
            val url = root.getString("url")
            require(referralCodeFromLink(url) != null)
            val members = root.optJSONArray("referrals")
            ReferralSnapshot(url, root.getInt("referrals_count"), root.getLong("balance_kopecks"),
                root.getLong("earned_kopecks"), root.getInt("commission_percent"),
                root.optInt("paid_referrals_count"), root.optInt("example_monthly_price_rub"),
                root.optBoolean("withdrawals_available"),
                List(minOf(members?.length() ?: 0, 50)) { index ->
                    val member = members!!.getJSONObject(index)
                    ReferralMember(member.getString("name"), member.getString("status"),
                        member.optLong("commission_kopecks"))
                })
        }
    }

    private fun request(path: String, token: String) = Request.Builder()
        .url(BuildConfig.API_BASE_URL.trimEnd('/') + path)
        .header("Authorization", "Bearer $token").header("X-iDrug-Channel", "googleplay")

    private companion object { val CLAIM_LOCK = Mutex() }
}
