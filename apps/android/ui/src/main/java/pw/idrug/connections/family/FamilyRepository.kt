package pw.idrug.connections.family

import android.content.Context
import java.io.IOException
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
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


data class FamilyMember(
    val userId: String,
    val name: String,
    val role: String,
    val status: String,
    val devices: Int,
    val isMe: Boolean,
)

data class FamilySnapshot(
    val available: Boolean,
    val role: String?,
    val ownerName: String?,
    val deviceLimit: Int,
    val devicesUsed: Int,
    val devicesAvailable: Int,
    val maxMembers: Int,
    val membersCount: Int,
    val canInvite: Boolean,
    val expiresAt: String?,
    val members: List<FamilyMember>,
) {
    val isOwner: Boolean get() = role == "owner"
}

data class FamilyInvite(val url: String, val expiresAt: String?)

class FamilyApiException(val status: Int, override val message: String) : IOException(message)

class FamilyRepository(context: Context, httpClient: OkHttpClient) {
    private val tokens = SecureTokenStore(context.applicationContext)
    private val store = FamilyInviteStore(context.applicationContext)
    private val client = httpClient.newBuilder()
        .callTimeout(12, TimeUnit.SECONDS)
        .followRedirects(false)
        .followSslRedirects(false)
        .retryOnConnectionFailure(false)
        .build()

    fun hasPendingInvite(): Boolean = store.pending() != null

    suspend fun acceptPendingInvite(): Boolean = withContext(Dispatchers.IO) {
        val inviteToken = store.pending() ?: return@withContext false
        val session = tokens.get() ?: return@withContext false
        try {
            execute(
                request("/api/v1/family/invites/$inviteToken/accept", session)
                    .post("{}".toRequestBody(JSON))
                    .build(),
            )
            if (tokens.get() == session) store.acknowledge(inviteToken)
            true
        } catch (error: FamilyApiException) {
            if (error.status == 404 || error.status == 410) store.acknowledge(inviteToken)
            throw error
        }
    }

    suspend fun load(): FamilySnapshot = withContext(Dispatchers.IO) {
        val session = tokens.get() ?: throw FamilyApiException(401, "Authentication required")
        parseFamily(execute(request("/api/v1/family", session).get().build()))
    }

    suspend fun createInvite(): FamilyInvite = withContext(Dispatchers.IO) {
        val session = tokens.get() ?: throw FamilyApiException(401, "Authentication required")
        val root = JSONObject(
            execute(
                request("/api/v1/family/invites", session)
                    .post("{}".toRequestBody(JSON))
                    .build(),
            ),
        )
        val invite = root.getJSONObject("invite")
        FamilyInvite(invite.getString("join_url"), invite.optString("expires_at").takeIf(String::isNotBlank))
    }

    suspend fun removeMember(userId: String): FamilySnapshot = withContext(Dispatchers.IO) {
        require(userId.isNotBlank() && userId.length <= 256)
        val session = tokens.get() ?: throw FamilyApiException(401, "Authentication required")
        val root = JSONObject(execute(request("/api/v1/family/members/${encodeSegment(userId)}", session).delete().build()))
        parseFamily(root.getJSONObject("family").toString())
    }

    suspend fun leave(): Unit = withContext(Dispatchers.IO) {
        val session = tokens.get() ?: throw FamilyApiException(401, "Authentication required")
        execute(
            request("/api/v1/family/leave", session)
                .post("{}".toRequestBody(JSON))
                .build(),
        )
        Unit
    }

    private fun request(path: String, token: String): Request.Builder = Request.Builder()
        .url(BuildConfig.API_BASE_URL.trimEnd('/') + path)
        .header("Authorization", "Bearer $token")
        .header("X-iDrug-Channel", "googleplay")
        .header("Cache-Control", "no-store")

    private suspend fun execute(request: Request): String {
        try {
            return client.newCall(request).withCancellableResponse { response ->
                val raw = response.body.readUtf8Limited(512 * 1024)
                currentCoroutineContext().ensureActive()
                if (!response.isSuccessful) throw FamilyApiException(response.code, errorMessage(raw, response.code))
                raw
            }
        } catch (error: IOException) {
            currentCoroutineContext().ensureActive()
            throw error
        }
    }

    private fun parseFamily(raw: String): FamilySnapshot {
        val root = JSONObject(raw)
        val membersJson = root.optJSONArray("members")
        val members = List(minOf(membersJson?.length() ?: 0, 32)) { index ->
            val item = membersJson!!.getJSONObject(index)
            FamilyMember(
                userId = item.getString("user_id"),
                name = item.optString("name").ifBlank { "Пользователь" },
                role = item.optString("role", "member"),
                status = item.optString("status"),
                devices = item.optInt("devices"),
                isMe = item.optBoolean("is_me"),
            )
        }
        return FamilySnapshot(
            available = root.optBoolean("available"),
            role = root.optString("role").takeIf(String::isNotBlank),
            ownerName = root.optJSONObject("owner")?.optString("name")?.takeIf(String::isNotBlank),
            deviceLimit = root.optInt("device_limit", 5).coerceAtLeast(1),
            devicesUsed = root.optInt("devices_used").coerceAtLeast(0),
            devicesAvailable = root.optInt("devices_available").coerceAtLeast(0),
            maxMembers = root.optInt("max_members", 5).coerceAtLeast(1),
            membersCount = root.optInt("members_count").coerceAtLeast(0),
            canInvite = root.optBoolean("can_invite"),
            expiresAt = root.optString("expires_at").takeIf(String::isNotBlank),
            members = members,
        )
    }

    private fun errorMessage(raw: String, status: Int): String = runCatching {
        val root = JSONObject(raw)
        when (val detail = root.opt("detail")) {
            is String -> detail
            is JSONObject -> detail.optString("message").ifBlank { detail.optString("code") }
            else -> root.optString("message")
        }.ifBlank { "Family request failed ($status)" }
    }.getOrDefault("Family request failed ($status)")

    private fun encodeSegment(value: String): String = java.net.URLEncoder.encode(value, Charsets.UTF_8.name()).replace("+", "%20")

    private companion object {
        val JSON = "application/json".toMediaType()
    }
}
