package pw.idrug.connections.support

import android.content.Context
import android.os.Build
import java.io.IOException
import java.util.concurrent.TimeUnit
import java.util.UUID
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import okhttp3.Call
import okhttp3.Callback
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.auth.SecureTokenStore
import pw.idrug.connections.auth.SecureTokenPurpose
import pw.idrug.connections.network.readUtf8Limited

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

@Serializable
private data class ConversationEnvelope(val conversation: SupportTicket? = null)

@Serializable
internal data class GuestSessionEnvelope(
    @SerialName("guest_id") val guestId: String,
    val token: String,
    @SerialName("expires_at") val expiresAt: String,
)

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

internal fun parseSupportConversation(raw: String): SupportTicket? =
    supportJson.decodeFromString<ConversationEnvelope>(raw).conversation?.let(::normalizeSupportTicket)

internal fun parseGuestSession(raw: String): GuestSessionEnvelope =
    supportJson.decodeFromString<GuestSessionEnvelope>(raw).also {
        require(it.guestId.startsWith("guest-") && it.guestId.length in 30..70)
        require(it.token.isNotBlank() && it.expiresAt.isNotBlank())
    }

internal fun mergeSupportTicket(previous: SupportTicket, update: SupportTicket): SupportTicket {
    require(previous.id == update.id)
    return normalizeSupportTicket(update.copy(messages = previous.messages + update.messages))
}

internal fun validSupportMessage(text: String): Boolean = text.trim().let {
    it.isNotEmpty() && it.codePointCount(0, it.length) <= 4000
}

/** One active support conversation per account. Old ticket routes remain a compatibility fallback. */
class SupportRepository(context: Context, client: OkHttpClient) {
    private val appContext = context.applicationContext
    private val tokens = SecureTokenStore(context.applicationContext)
    private val guestTokens = SecureTokenStore(context.applicationContext, SecureTokenPurpose.SUPPORT_GUEST)
    private val guestCredentialMutex = Mutex()
    @Volatile
    private var guestCredentialReady = false
    private val guestSessionPrefs = appContext.getSharedPreferences("support_guest", Context.MODE_PRIVATE)
    private val http = client.newBuilder()
        .callTimeout(25, TimeUnit.SECONDS)
        .followRedirects(false)
        .followSslRedirects(false)
        .retryOnConnectionFailure(false)
        .build()

    fun session(): String = tokens.snapshot()?.let { "account-${it.generation}" } ?: guestSessionId()

    @Synchronized
    private fun guestSessionId(): String {
        val id = guestSessionPrefs.getString("id", null)?.takeIf { it.startsWith("guest-") }
        if (guestSessionPrefs.getBoolean("had_secure_token", false) &&
            !guestCredentialReady && guestTokens.get() == null
        ) {
            return rotateGuestSession()
        }
        return id ?: rotateGuestSession()
    }

    @Synchronized
    private fun rotateGuestSession(): String =
        "guest-${UUID.randomUUID().toString().replace("-", "")}".also { id ->
            guestSessionPrefs.edit().putString("id", id).putBoolean("had_secure_token", false).commit()
            guestCredentialReady = false
        }

    suspend fun conversation(session: String): SupportTicket? = try {
        parseSupportConversation(request(session, "/conversation"))
    } catch (error: SupportHttpException) {
        if (error.status != 404) throw error
        parseSupportTickets(request(session, "/tickets")).firstOrNull(SupportTicket::open)
    }

    suspend fun tickets(session: String): List<SupportTicket> =
        parseSupportTickets(request(session, "/tickets"))

    suspend fun send(
        session: String,
        current: SupportTicket?,
        category: String,
        message: String,
    ): SupportTicket {
        require(category in SUPPORT_CATEGORIES)
        return try {
            parseSupportTicket(
                request(
                    session = session,
                    suffix = "/messages",
                    body = payload(message, category),
                ),
            )
        } catch (error: SupportHttpException) {
            if (error.status != 404) throw error
            // Compatibility with the previous server contract.
            if (current == null) {
                parseSupportTicket(request(session, "/tickets", payload(message, category)))
            } else {
                request(session, "/tickets/${current.id}/messages", payload(message))
                val update = parseSupportTicket(request(session, "/tickets/${current.id}?after_id=0"))
                normalizeSupportTicket(update)
            }
        }
    }

    suspend fun close(session: String, current: SupportTicket) {
        try {
            request(session, "/conversation/close", "{}")
        } catch (error: SupportHttpException) {
            if (error.status != 404) throw error
            request(session, "/tickets/${current.id}/close", "{}")
        }
    }

    private fun payload(message: String, category: String? = null): String {
        require(validSupportMessage(message))
        return buildJsonObject {
            put("message", message.trim())
            category?.let { put("category", it) }
        }.toString()
    }

    private suspend fun guestCredential(): String = guestCredentialMutex.withLock {
        if (guestCredentialReady) {
            guestTokens.get()?.let { return@withLock it }
            rotateGuestSession()
        }
        val previous = guestTokens.get()
        val response = try {
            createGuestSession(previous)
        } catch (error: SupportHttpException) {
            when {
                error.status == 401 && previous != null -> {
                    guestTokens.clearToken()
                    rotateGuestSession()
                    createGuestSession(null)
                }
                else -> throw error
            }
        }
        val credential = parseGuestSession(response)
        if (!guestTokens.set(credential.token)) throw IOException("Could not store support credential")
        guestSessionPrefs.edit().putBoolean("had_secure_token", true).commit()
        guestCredentialReady = true
        credential.token
    }

    private suspend fun createGuestSession(previous: String?): String {
        val builder = Request.Builder()
            .url(BuildConfig.API_BASE_URL.trimEnd('/') + "/api/v1/support/guest-session")
            .post("{}".toRequestBody("application/json".toMediaType()))
            .header("Cache-Control", "no-store")
        previous?.let { builder.header("X-iDrug-Guest-Token", it) }
        return execute(builder)
    }

    private suspend fun request(session: String, suffix: String, body: String? = null): String =
        withContext(Dispatchers.IO) {
            requireSession(session)
            val builder = Request.Builder()
                .url(BuildConfig.API_BASE_URL.trimEnd('/') + "/api/v1/support" + suffix)
                .header("X-iDrug-Channel", "googleplay")
                .header("X-iDrug-Client", "android")
                .header("X-iDrug-Client-Name", "iDrug Connections")
                .header("X-App-Version", BuildConfig.VERSION_NAME)
                .header("X-Device-OS", "Android")
                .header("X-Ver-OS", Build.VERSION.RELEASE.orEmpty())
                .header("X-Device-Model", Build.MODEL.orEmpty())
                .header("Cache-Control", "no-store")
            val authToken = tokens.get()?.takeIf(String::isNotBlank)
            if (authToken != null) {
                builder.header("Authorization", "Bearer $authToken")
            } else {
                builder.header("X-iDrug-Guest-Token", guestCredential())
            }
            body?.let { builder.post(it.toRequestBody("application/json".toMediaType())) }
            requireSession(session)
            val raw = try {
                execute(builder)
            } catch (error: SupportHttpException) {
                if (authToken != null && error.status in setOf(401, 403) &&
                    this@SupportRepository.session() == session && tokens.get() != authToken) {
                    throw IOException("Support credential renewed")
                }
                if (authToken == null && error.status == 401) {
                    guestTokens.clearToken()
                    rotateGuestSession()
                    throw SupportGuestSessionExpiredException()
                }
                throw error
            }
            requireSession(session)
            raw
        }

    private fun requireSession(expected: String) {
        val current = session()
        if (current == expected) return
        if (expected.startsWith("guest-") && current.startsWith("guest-")) {
            throw SupportGuestSessionExpiredException()
        }
        throw CancellationException("Account changed")
    }

    private suspend fun execute(builder: Request.Builder): String {
        val call = http.newCall(builder.build())
        return suspendCancellableCoroutine { continuation ->
            continuation.invokeOnCancellation { call.cancel() }
            call.enqueue(object : Callback {
                override fun onFailure(call: Call, e: IOException) {
                    continuation.resumeWith(Result.failure(e))
                }

                override fun onResponse(call: Call, response: Response) {
                    continuation.resumeWith(
                        runCatching {
                            response.use {
                                if (!it.isSuccessful) throw SupportHttpException(it.code)
                                it.body.readUtf8Limited(2 * 1024 * 1024)
                            }
                        },
                    )
                }
            })
        }
    }

    private companion object {
        val SUPPORT_CATEGORIES = setOf("connection", "payment", "devices", "account", "other")
    }
}

internal class SupportGuestSessionExpiredException : IOException("Support guest credential expired")
