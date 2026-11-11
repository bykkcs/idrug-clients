package pw.idrug.connections.account

import android.content.Context
import java.net.URI
import java.util.Locale
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.MultipartBody
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.auth.SecureTokenStore
import pw.idrug.connections.auth.AccountSession
import pw.idrug.connections.auth.sameAccountSession
import pw.idrug.connections.network.readUtf8Limited
import pw.idrug.connections.network.withCancellableResponse

data class PaymentOption(
    val days: Int,
    val label: String,
    val priceRub: Int
)

data class PromoQuote(
    val code: String,
    val days: Int,
    val discountRub: Int,
    val bonusDays: Int,
    val finalPriceRub: Int
)

data class AccountSnapshot(
    val userId: String?,
    val displayName: String,
    val email: String?,
    val avatarUrl: String?,
    val subscriptionStatus: String,
    val daysLeft: Int,
    val expiresAt: String?,
    val subscriptionUrl: String?,
    val freeTrialAvailable: Boolean = false,
    val telegramLinked: Boolean,
    val telegramId: String?,
    val telegramBotUrl: String?,
    val authProvider: String?,
    val googleLinked: Boolean,
    val paymentOptions: List<PaymentOption>
) {
    val subscriptionActive: Boolean
        get() = subscriptionStatus == "active" && !subscriptionUrl.isNullOrBlank()
}

data class PaymentSession(val url: String, val orderId: String?)

enum class AccountDeviceState {
    ACTIVE,
    SYNCING,
    REMOVING
}

internal fun AccountDeviceState.canUnlink(): Boolean = this != AccountDeviceState.REMOVING

data class AccountDevice(
    /** Opaque backend identifier. It must never be rendered as a user-facing HWID. */
    val id: String,
    val name: String,
    val os: String?,
    val osVersion: String?,
    val model: String?,
    val firstSeenAt: String?,
    val lastUsedAt: String?,
    val state: AccountDeviceState,
    val ownerName: String?,
    val isMine: Boolean,
    val canDelete: Boolean
)

data class AccountDevicesSnapshot(
    val limit: Int,
    val used: Int,
    val available: Int,
    val overLimit: Boolean,
    val enforcement: String?,
    val panels: List<String>,
    val devices: List<AccountDevice>
)

enum class AccountDeviceRemovalStatus {
    COMPLETED,
    REMOVING
}

data class AccountDeviceRemoval(
    val status: AccountDeviceRemovalStatus,
    val deviceId: String,
    val pendingPanels: List<String>
)

class AccountDeviceApiException(
    val statusCode: Int,
    val errorCode: String?
) : IllegalStateException("iDrug device API request failed with HTTP $statusCode")

class AccountRepository(
    context: Context,
    private val httpClient: OkHttpClient
) {
    private val context = context.applicationContext
    private val authPrefs = context.getSharedPreferences(AUTH_PREFS, Context.MODE_PRIVATE)
    private val tokenStore = SecureTokenStore(this.context)
    private val playPayments = pw.idrug.connections.play.PlayPaymentGateway(this.context, httpClient)

    val isLoggedIn: Boolean
        get() = tokenStore.hasToken()

    fun token(): String? = tokenStore.get()
    fun session(): AccountSession? = tokenStore.snapshot()
    fun isCurrentSession(session: AccountSession?): Boolean = tokenStore.matchesSession(session)

    suspend fun paymentVisible(): pw.idrug.connections.play.PaymentVisibility = withContext(Dispatchers.IO) {
        val session = session() ?: return@withContext pw.idrug.connections.play.PaymentVisibility.UNAVAILABLE
        val visible = playPayments.paymentVisible(session.token)
        ensureCurrentSession(session)
        visible
    }

    suspend fun loadAccount(): AccountSnapshot = withContext(Dispatchers.IO) {
        val session = session() ?: throw AccountAuthRequiredException()
        val token = session.token
        val request = Request.Builder()
            .url(accountSummaryUrl(BuildConfig.API_BASE_URL))
            .header("Authorization", "Bearer $token")
            .header("X-iDrug-Channel", "googleplay")
            .build()
        httpClient.newCall(request).withCancellableResponse { response ->
            val raw = response.body.readUtf8Limited(MAX_API_RESPONSE_BYTES)
            ensureCurrentSession(session)
            if (response.code == 401 || response.code == 403) accountAuthorizationFailure(session, session())
            check(response.isSuccessful) { responseError(raw, response.code) }
            val account = parseAccount(JSONObject(raw))
            ensureCurrentSession(session)
            persistAccountSnapshot(account)
            account
        }
    }

    suspend fun claimPendingReferral() {
        pw.idrug.connections.referral.ReferralRepository(context, httpClient).claimPending()
    }

    suspend fun claimFreeTrial(): Unit = withContext(Dispatchers.IO) {
        val session = session() ?: throw AccountAuthRequiredException()
        val currentToken = session.token
        val request = Request.Builder()
            .url(BuildConfig.API_BASE_URL.trimEnd('/') + "/api/v1/me/free-trial")
            .header("Authorization", "Bearer $currentToken")
            .header("X-iDrug-Channel", "googleplay")
            .post("{}".toRequestBody("application/json".toMediaType()))
            .build()
        httpClient.newCall(request).withCancellableResponse { response ->
            val raw = response.body.readUtf8Limited(MAX_API_RESPONSE_BYTES)
            ensureCurrentSession(session)
            if (response.code == 401 || response.code == 403) accountAuthorizationFailure(session, session())
            check(response.isSuccessful) { responseError(raw, response.code) }
        }
    }

    suspend fun telegramBindingUrl(): String {
        val session = session() ?: throw AccountAuthRequiredException()
        val token = session.token
        val payload = playPayments.telegramBinding(token)
        ensureCurrentSession(session)
        val url = payload.optString("url")
        requireSafeHttpsUrl(url, "ссылку Telegram")
        val uri = java.net.URI(url)
        check(uri.host == "t.me" && uri.userInfo == null && uri.port == -1 &&
            uri.path.matches(Regex("/[A-Za-z0-9_]+")) && uri.rawQuery == "start=migrate" &&
            uri.fragment == null) { "Некорректная ссылка привязки Telegram" }
        return url
    }

    suspend fun createPayment(days: Int, promoCode: String = ""): PaymentSession = withContext(Dispatchers.IO) {
        val session = session() ?: throw AccountAuthRequiredException()
        val token = session.token
        val payload = playPayments.createPayment(token, days, promoCode)
        ensureCurrentSession(session)
        val paymentUrl = payload.optString("payment_url").takeIf(String::isNotBlank)
            ?: error("Сервер не вернул ссылку для оплаты")
        requireSafeHttpsUrl(paymentUrl, "платёжную ссылку")
        PaymentSession(
            url = paymentUrl,
            orderId = payload.optString("uuid").takeIf(String::isNotBlank)
        )
    }

    suspend fun validatePromo(days: Int, promoCode: String): PromoQuote = withContext(Dispatchers.IO) {
        val session = session() ?: throw AccountAuthRequiredException()
        val token = session.token
        val normalizedCode = promoCode.trim()
        require(days in 1..3660 && normalizedCode.isNotBlank() && normalizedCode.length <= 64)
        val request = Request.Builder()
            .url(BuildConfig.API_BASE_URL + "/api/promos/validate")
            .header("Authorization", "Bearer $token")
            .header("X-iDrug-Channel", "googleplay")
            .post(JSONObject().put("duration", days).put("code", normalizedCode).toString()
                .toRequestBody("application/json".toMediaType()))
            .build()
        httpClient.newCall(request).withCancellableResponse { response ->
            val raw = response.body.readUtf8Limited(MAX_API_RESPONSE_BYTES)
            ensureCurrentSession(session)
            check(response.isSuccessful) { responseError(raw, response.code) }
            val promo = JSONObject(raw).getJSONObject("promo")
            PromoQuote(
                code = promo.getString("code"),
                days = days,
                discountRub = promo.getInt("discount_rub"),
                bonusDays = promo.getInt("bonus_days"),
                finalPriceRub = promo.getInt("final_price_rub")
            )
        }
    }

    suspend fun loadDevices(): AccountDevicesSnapshot = withContext(Dispatchers.IO) {
        val session = session() ?: throw AccountAuthRequiredException()
        val token = session.token
        val request = Request.Builder()
            .url(accountDevicesUrl(BuildConfig.API_BASE_URL))
            .header("Authorization", "Bearer $token")
            .header("X-iDrug-Channel", "googleplay")
            .get()
            .build()
        httpClient.newCall(request).withCancellableResponse { response ->
            val raw = response.body.readUtf8Limited(MAX_API_RESPONSE_BYTES)
            ensureCurrentSession(session)
            if (response.code == 401 || response.code == 403) accountAuthorizationFailure(session, session())
            if (!response.isSuccessful) {
                throw AccountDeviceApiException(
                    statusCode = response.code,
                    errorCode = AccountDevicePayloadParser.parseErrorCode(raw)
                )
            }
            AccountDevicePayloadParser.parseSnapshot(raw).also { ensureCurrentSession(session) }
        }
    }

    suspend fun deleteDevice(deviceId: String): AccountDeviceRemoval =
        withContext(Dispatchers.IO) {
            require(deviceId.isNotBlank() && deviceId.length <= MAX_DEVICE_ID_LENGTH) {
                "Invalid opaque device identifier"
            }
            val session = session() ?: throw AccountAuthRequiredException()
            val token = session.token
            val request = Request.Builder()
                .url(accountDeviceDeleteUrl(BuildConfig.API_BASE_URL, deviceId))
                .header("Authorization", "Bearer $token")
                .delete()
                .build()
            httpClient.newCall(request).withCancellableResponse { response ->
                val raw = response.body.readUtf8Limited(MAX_API_RESPONSE_BYTES)
                ensureCurrentSession(session)
                if (response.code == 401 || response.code == 403) {
                    accountAuthorizationFailure(session, session())
                }
                if (!response.isSuccessful) {
                    throw AccountDeviceApiException(
                        statusCode = response.code,
                        errorCode = AccountDevicePayloadParser.parseErrorCode(raw)
                    )
                }
                AccountDevicePayloadParser.parseRemoval(
                    raw = raw,
                    requestedDeviceId = deviceId
                ).also { ensureCurrentSession(session) }
            }
        }

    fun logoutLocal() {
        tokenStore.clearAll()
    }

    private suspend fun ensureCurrentSession(requestSession: AccountSession) {
        currentCoroutineContext().ensureActive()
        requireSameAccountSession(requestSession, session())
    }

    private fun parseAccount(root: JSONObject): AccountSnapshot {
        val user = root.optJSONObject("user") ?: JSONObject()
        val telegram = root.optJSONObject("telegram") ?: JSONObject()
        val subscription = root.optJSONObject("subscription")
        val prices = root.optJSONObject("prices") ?: JSONObject()
        val durations = root.optJSONObject("durations") ?: JSONObject()
        val options = buildList {
            val keys = prices.keys().asSequence().toList()
                .mapNotNull(String::toIntOrNull)
                .sorted()
            keys.forEach { days ->
                val price = prices.optInt(days.toString(), -1)
                if (price >= 0) {
                    add(
                        PaymentOption(
                            days = days,
                            label = durations.optString(days.toString()).ifBlank {
                                when {
                                    days % 365 == 0 -> "${days / 365} год"
                                    days % 30 == 0 -> "${days / 30} мес."
                                    else -> "$days дней"
                                }
                            },
                            priceRub = price
                        )
                    )
                }
            }
        }
        val email = user.optString("email").takeIf(String::isNotBlank)
        val displayName = sequenceOf(
            user.optString("first_name"),
            user.optString("username"),
            email.orEmpty()
        ).firstOrNull(String::isNotBlank) ?: "Пользователь iDrug"
        val subscriptionUrl = subscription?.optString("subscription_url")
            ?.takeIf(String::isNotBlank)
            ?.also { requireSafeHttpsUrl(it, "ссылку подписки") }
        val botUrl = telegram.optString("bot_url")
            .takeIf(String::isNotBlank)
            ?.also { requireSafeHttpsUrl(it, "ссылку Telegram") }
        val backendAuthProvider = user.optString("auth_provider")
            .ifBlank { root.optString("auth_provider") }
            .takeIf(String::isNotBlank)
        val localAuthProvider = authPrefs.getString("auth_provider", null)
            ?.takeIf(String::isNotBlank)
        return AccountSnapshot(
            userId = user.optString("telegram_id").takeIf(String::isNotBlank),
            displayName = displayName,
            email = email,
            avatarUrl = user.optString("photo_url").takeIf(String::isNotBlank),
            subscriptionStatus = subscription?.optString("status") ?: "registered",
            daysLeft = subscription?.optInt("days_left", 0) ?: 0,
            expiresAt = subscription?.optString("expires_at")?.takeIf(String::isNotBlank),
            subscriptionUrl = subscriptionUrl,
            freeTrialAvailable = root.optBoolean("free_trial_available", false),
            telegramLinked = telegram.optBoolean("linked", false),
            telegramId = telegram.optString("telegram_id").takeIf(String::isNotBlank),
            telegramBotUrl = botUrl,
            authProvider = backendAuthProvider ?: localAuthProvider,
            googleLinked = sequenceOf(backendAuthProvider, localAuthProvider)
                .filterNotNull()
                .any { it.contains("google", ignoreCase = true) },
            paymentOptions = options
        )
    }

    private fun persistAccountSnapshot(account: AccountSnapshot) {
        authPrefs.edit().apply {
            putString("username", account.displayName)
            account.email?.let { putString("email", it) }
            account.avatarUrl?.let { putString("photo_url", it) }
            account.telegramId?.let { putString("telegram_id", it) }
        }.apply()
    }

    private fun responseError(raw: String, statusCode: Int): String {
        val detail = runCatching {
            val json = JSONObject(raw)
            json.optString("detail").ifBlank { json.optString("error") }
        }.getOrNull()
        return detail?.takeIf(String::isNotBlank) ?: "Сервер iDrug ответил с ошибкой $statusCode"
    }

    private fun requireSafeHttpsUrl(raw: String, label: String) {
        val uri = runCatching { URI(raw) }.getOrNull()
        require(uri?.scheme.equals("https", ignoreCase = true) && !uri?.host.isNullOrBlank()) {
            "Сервер вернул небезопасную $label"
        }
    }

    private companion object {
        const val AUTH_PREFS = "auth"
        const val MAX_API_RESPONSE_BYTES = 1024 * 1024
        const val MAX_DEVICE_ID_LENGTH = 512
    }
}

class AccountAuthRequiredException : IllegalStateException("Войдите в аккаунт iDrug")

/** A late response from the previous account must not update or sign out the new one. */
internal fun requireSameAccountSession(requestSession: AccountSession, currentSession: AccountSession?) {
    if (!sameAccountSession(requestSession, currentSession)) throw CancellationException("Account session changed")
}

/** An old credential's rejection must never sign out its successfully renewed successor. */
internal fun accountAuthorizationFailure(request: AccountSession, current: AccountSession?): Nothing {
    requireSameAccountSession(request, current)
    if (request.token != current?.token) throw CancellationException("Credential renewed")
    throw AccountAuthRequiredException()
}

internal fun accountDevicesUrl(baseUrl: String): HttpUrl =
    "${baseUrl.trimEnd('/')}/api/v1/me/devices".toHttpUrl()

internal fun accountSummaryUrl(baseUrl: String): HttpUrl =
    "${baseUrl.trimEnd('/')}/api/v1/me".toHttpUrl()

internal fun accountDeviceDeleteUrl(baseUrl: String, deviceId: String): HttpUrl =
    accountDevicesUrl(baseUrl)
        .newBuilder()
        .addPathSegment(deviceId)
        .build()

internal fun AccountDevicesSnapshot.afterRemoval(
    removal: AccountDeviceRemoval
): AccountDevicesSnapshot {
    // The local API is authoritative for access enforcement.  Panel cleanup can
    // continue in the background, but the app should free the slot immediately.
    val removedCount = devices.count { it.id == removal.deviceId }
    if (removedCount == 0) return this
    val nextUsed = (used - removedCount).coerceAtLeast(0)
    return copy(
        used = nextUsed,
        available = (limit - nextUsed).coerceAtLeast(0),
        overLimit = nextUsed > limit,
        devices = devices.filterNot { it.id == removal.deviceId }
    )
}

internal object AccountDevicePayloadParser {
    private val json = Json { ignoreUnknownKeys = true }

    fun parseSnapshot(raw: String): AccountDevicesSnapshot {
        val root = parseObject(raw)
        val limit = root.requiredInt("limit")
        require(limit in 0..MAX_ACCOUNT_DEVICES) { "Invalid device limit" }
        val used = root.requiredInt("used")
        val available = root.requiredInt("available")
        require(used >= 0 && available >= 0) { "Invalid device usage" }

        val devices = (root["devices"] as? JsonArray)
            ?.map { it.jsonObject.toDevice() }
            ?: throw IllegalArgumentException("Missing devices")
        require(devices.map(AccountDevice::id).distinct().size == devices.size) {
            "Duplicate device identifiers"
        }

        return AccountDevicesSnapshot(
            limit = limit,
            used = used,
            available = available,
            overLimit = root.requiredBoolean("over_limit"),
            enforcement = root.optionalString("enforcement", MAX_SHORT_FIELD_LENGTH),
            panels = root["panels"].panelNames(),
            devices = devices
        )
    }

    fun parseRemoval(raw: String, requestedDeviceId: String): AccountDeviceRemoval {
        if (raw.isBlank()) {
            return AccountDeviceRemoval(
                status = AccountDeviceRemovalStatus.COMPLETED,
                deviceId = requestedDeviceId,
                pendingPanels = emptyList()
            )
        }
        val root = parseObject(raw)
        val status = when (root.requiredString("status", MAX_SHORT_FIELD_LENGTH)
            .lowercase(Locale.ROOT)) {
            "removing" -> AccountDeviceRemovalStatus.REMOVING
            else -> throw IllegalArgumentException("Unsupported device removal status")
        }
        val responseDeviceId = root.requiredString("device_id", MAX_DEVICE_ID_LENGTH)
        require(responseDeviceId == requestedDeviceId) {
            "Device removal response does not match the request"
        }
        return AccountDeviceRemoval(
            status = status,
            deviceId = responseDeviceId,
            pendingPanels = root["pending_panels"].panelNames()
        )
    }

    fun parseErrorCode(raw: String): String? = runCatching {
        val root = parseObject(raw)
        root.optionalString("code", MAX_SHORT_FIELD_LENGTH)
            ?: root.optionalString("error", MAX_SHORT_FIELD_LENGTH)
            ?: (root["detail"] as? JsonObject)
                ?.optionalString("code", MAX_SHORT_FIELD_LENGTH)
    }.getOrNull()

    private fun parseObject(raw: String): JsonObject =
        json.parseToJsonElement(raw).jsonObject

    private fun JsonObject.toDevice(): AccountDevice {
        val state = when (requiredString("state", MAX_SHORT_FIELD_LENGTH)
            .lowercase(Locale.ROOT)) {
            "active" -> AccountDeviceState.ACTIVE
            "syncing" -> AccountDeviceState.SYNCING
            "removing" -> AccountDeviceState.REMOVING
            else -> throw IllegalArgumentException("Unsupported device state")
        }
        return AccountDevice(
            id = requiredString("id", MAX_DEVICE_ID_LENGTH),
            name = requiredString("name", MAX_DEVICE_NAME_LENGTH),
            os = optionalString("os", MAX_SHORT_FIELD_LENGTH),
            osVersion = optionalString("os_version", MAX_SHORT_FIELD_LENGTH),
            model = optionalString("model", MAX_DEVICE_NAME_LENGTH),
            firstSeenAt = optionalString("first_seen_at", MAX_TIMESTAMP_LENGTH),
            lastUsedAt = optionalString("last_used_at", MAX_TIMESTAMP_LENGTH),
            state = state,
            ownerName = optionalString("owner_name", MAX_DEVICE_NAME_LENGTH),
            isMine = requiredBoolean("is_mine"),
            canDelete = requiredBoolean("can_delete")
        )
    }

    private fun JsonObject.requiredInt(name: String): Int =
        this[name]?.jsonPrimitive?.intOrNull
            ?: throw IllegalArgumentException("Missing integer field: $name")

    private fun JsonObject.requiredBoolean(name: String): Boolean {
        val value = this[name]?.jsonPrimitive?.contentOrNull
            ?: throw IllegalArgumentException("Missing boolean field: $name")
        return when (value.lowercase(Locale.ROOT)) {
            "true" -> true
            "false" -> false
            else -> throw IllegalArgumentException("Invalid boolean field: $name")
        }
    }

    private fun JsonObject.requiredString(name: String, maxLength: Int): String =
        optionalString(name, maxLength)
            ?: throw IllegalArgumentException("Missing string field: $name")

    private fun JsonObject.optionalString(name: String, maxLength: Int): String? {
        val value = this[name]?.jsonPrimitive?.contentOrNull?.trim()
            ?.takeIf(String::isNotBlank)
            ?: return null
        require(value.length <= maxLength) { "Field is too long: $name" }
        return value
    }

    private fun JsonElement?.panelNames(): List<String> = when (this) {
        is JsonArray -> mapNotNull { element ->
            when (element) {
                is JsonObject -> element.optionalString("id", MAX_SHORT_FIELD_LENGTH)
                    ?: element.optionalString("name", MAX_SHORT_FIELD_LENGTH)
                else -> element.jsonPrimitive.contentOrNull
                    ?.trim()
                    ?.takeIf(String::isNotBlank)
                    ?.also {
                        require(it.length <= MAX_SHORT_FIELD_LENGTH) {
                            "Panel identifier is too long"
                        }
                    }
            }
        }.distinct()

        is JsonObject -> keys
            .onEach {
                require(it.isNotBlank() && it.length <= MAX_SHORT_FIELD_LENGTH) {
                    "Invalid panel identifier"
                }
            }
            .sorted()

        else -> emptyList()
    }

    private const val MAX_ACCOUNT_DEVICES = 5
    private const val MAX_DEVICE_ID_LENGTH = 512
    private const val MAX_DEVICE_NAME_LENGTH = 160
    private const val MAX_SHORT_FIELD_LENGTH = 96
    private const val MAX_TIMESTAMP_LENGTH = 64
}
