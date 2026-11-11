package pw.idrug.connections.engine.data.network

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlin.io.encoding.Base64

enum class SubscriptionFailureReason {
    INVALID_URL,
    UNSAFE_REDIRECT,
    TOO_MANY_REDIRECTS,
    DEVICE_LIMIT_EXCEEDED,
    DEVICE_ID_REQUIRED,
    DEVICE_REVOKED,
    SUBSCRIPTION_EXPIRED,
    ACCESS_DENIED,
    RATE_LIMITED,
    TEMPORARILY_UNAVAILABLE,
    INVALID_RESPONSE,
    NO_CONFIGURATIONS,
    RESPONSE_TOO_LARGE,
    HTTP_ERROR,
    NETWORK_ERROR
}

enum class SubscriptionFailureRetryability {
    RETRYABLE,
    TERMINAL
}

/**
 * Stable data/domain error returned by subscription refreshes.
 *
 * [retainedConfigurationCount] is filled by the repository only after a previously saved
 * subscription fails to refresh. This lets presentation code explain that the last working
 * tunnels are still available without coupling the network layer to storage.
 */
class SubscriptionFailure(
    val reason: SubscriptionFailureReason,
    val retryability: SubscriptionFailureRetryability,
    message: String,
    val problem: SubscriptionProblem? = null,
    val httpStatus: Int? = problem?.status,
    val retainedConfigurationCount: Int = 0,
    cause: Throwable? = null
) : Exception(message, cause) {
    val isRetryable: Boolean
        get() = retryability == SubscriptionFailureRetryability.RETRYABLE

    val retainsLastGoodConfigurations: Boolean
        get() = retainedConfigurationCount > 0

    fun retainingConfigurations(count: Int): SubscriptionFailure {
        val safeCount = count.coerceAtLeast(0)
        if (safeCount == retainedConfigurationCount) return this
        return SubscriptionFailure(
            reason = reason,
            retryability = retryability,
            message = message ?: defaultMessage(reason),
            problem = problem,
            httpStatus = httpStatus,
            retainedConfigurationCount = safeCount,
            cause = this
        )
    }

    companion object {
        fun invalidUrl(): SubscriptionFailure = terminal(
            reason = SubscriptionFailureReason.INVALID_URL,
            message = "Invalid subscription URL."
        )

        fun unsafeRedirect(message: String): SubscriptionFailure = terminal(
            reason = SubscriptionFailureReason.UNSAFE_REDIRECT,
            message = message
        )

        fun tooManyRedirects(): SubscriptionFailure = terminal(
            reason = SubscriptionFailureReason.TOO_MANY_REDIRECTS,
            message = "Too many subscription redirects."
        )

        fun noConfigurations(): SubscriptionFailure = terminal(
            reason = SubscriptionFailureReason.NO_CONFIGURATIONS,
            message = "No valid configurations found in subscription."
        )

        fun responseTooLarge(): SubscriptionFailure = terminal(
            reason = SubscriptionFailureReason.RESPONSE_TOO_LARGE,
            message = "Subscription response is too large."
        )

        fun invalidResponse(message: String): SubscriptionFailure = terminal(
            reason = SubscriptionFailureReason.INVALID_RESPONSE,
            message = message
        )

        fun network(message: String, cause: Throwable? = null): SubscriptionFailure =
            SubscriptionFailure(
                reason = SubscriptionFailureReason.NETWORK_ERROR,
                retryability = SubscriptionFailureRetryability.RETRYABLE,
                message = "Network error: ${message.safeFailureText()}",
                cause = cause
            )

        internal fun fromProblem(
            problem: SubscriptionProblem,
            fallbackHttpStatus: Int
        ): SubscriptionFailure {
            val status = problem.status ?: fallbackHttpStatus.takeIf { it > 0 }
            val normalizedCode = problem.code.normalizedProblemCode()
            val message = problem.detail
                ?.safeFailureText()
                ?.takeIf(String::isNotBlank)
                ?: problem.title
                    ?.safeFailureText()
                    ?.takeIf(String::isNotBlank)

            return when {
                normalizedCode in DEVICE_LIMIT_CODES -> terminal(
                    reason = SubscriptionFailureReason.DEVICE_LIMIT_EXCEEDED,
                    message = message ?: "The subscription device limit has been reached.",
                    problem = problem,
                    status = status
                )
                normalizedCode in DEVICE_ID_REQUIRED_CODES -> terminal(
                    reason = SubscriptionFailureReason.DEVICE_ID_REQUIRED,
                    message = message ?: "This subscription requires a device identifier.",
                    problem = problem,
                    status = status
                )
                normalizedCode in DEVICE_REVOKED_CODES -> terminal(
                    reason = SubscriptionFailureReason.DEVICE_REVOKED,
                    message = message ?: "This device has been removed from the subscription.",
                    problem = problem,
                    status = status
                )
                normalizedCode in EXPIRED_CODES || status == 410 -> terminal(
                    reason = SubscriptionFailureReason.SUBSCRIPTION_EXPIRED,
                    message = message ?: "The subscription has expired.",
                    problem = problem,
                    status = status
                )
                normalizedCode in RATE_LIMIT_CODES || status == 429 -> retryable(
                    reason = SubscriptionFailureReason.RATE_LIMITED,
                    message = message ?: "Too many subscription requests. Try again later.",
                    problem = problem,
                    status = status
                )
                normalizedCode in TEMPORARY_CODES ||
                    status == 408 ||
                    status == 425 ||
                    status != null && status >= 500 -> retryable(
                    reason = SubscriptionFailureReason.TEMPORARILY_UNAVAILABLE,
                    message = message ?: "The subscription service is temporarily unavailable.",
                    problem = problem,
                    status = status
                )
                status == 401 || status == 403 -> terminal(
                    reason = SubscriptionFailureReason.ACCESS_DENIED,
                    message = message ?: "Subscription access was denied.",
                    problem = problem,
                    status = status
                )
                status != null && status !in 200..299 -> terminal(
                    reason = SubscriptionFailureReason.HTTP_ERROR,
                    message = message ?: "Subscription server returned HTTP $status.",
                    problem = problem,
                    status = status
                )
                normalizedCode != null -> terminal(
                    reason = SubscriptionFailureReason.INVALID_RESPONSE,
                    message = message ?: "Subscription server returned an unsupported error.",
                    problem = problem,
                    status = status
                )
                else -> terminal(
                    reason = SubscriptionFailureReason.INVALID_RESPONSE,
                    message = message ?: "Subscription server returned an invalid response.",
                    problem = problem,
                    status = status
                )
            }
        }

        private fun terminal(
            reason: SubscriptionFailureReason,
            message: String,
            problem: SubscriptionProblem? = null,
            status: Int? = problem?.status
        ): SubscriptionFailure = SubscriptionFailure(
            reason = reason,
            retryability = SubscriptionFailureRetryability.TERMINAL,
            message = message.safeFailureText(),
            problem = problem,
            httpStatus = status
        )

        private fun retryable(
            reason: SubscriptionFailureReason,
            message: String,
            problem: SubscriptionProblem? = null,
            status: Int? = problem?.status
        ): SubscriptionFailure = SubscriptionFailure(
            reason = reason,
            retryability = SubscriptionFailureRetryability.RETRYABLE,
            message = message.safeFailureText(),
            problem = problem,
            httpStatus = status
        )

        private fun defaultMessage(reason: SubscriptionFailureReason): String =
            reason.name.lowercase().replace('_', ' ')

        private val DEVICE_LIMIT_CODES = setOf(
            "device_limit",
            "device_limit_exceeded",
            "device_limit_reached",
            "hwid_limit",
            "hwid_limit_exceeded",
            "too_many_devices"
        )
        private val DEVICE_ID_REQUIRED_CODES = setOf(
            "device_id_required",
            "hwid_required",
            "hwid_header_required"
        )
        private val DEVICE_REVOKED_CODES = setOf(
            "device_revoked",
            "device_unlinked",
            "hwid_revoked"
        )
        private val EXPIRED_CODES = setOf(
            "expired",
            "subscription_expired"
        )
        private val RATE_LIMIT_CODES = setOf(
            "rate_limit",
            "rate_limited",
            "too_many_requests"
        )
        private val TEMPORARY_CODES = setOf(
            "backend_unavailable",
            "panel_unavailable",
            "service_unavailable",
            "temporary_unavailable",
            "temporarily_unavailable"
        )
    }
}

data class SubscriptionProblem(
    val type: String? = null,
    val title: String? = null,
    val status: Int? = null,
    val detail: String? = null,
    val instance: String? = null,
    val code: String? = null,
    val limit: Int? = null,
    val used: Int? = null,
    val manageUrl: String? = null,
    val retryAfterSeconds: Long? = null
)

/**
 * Parses both the current subscription headers and RFC 9457-style problem JSON.
 *
 * Header values win over JSON extensions because the legacy `/sub/{token}` endpoint can only
 * safely return an empty body while still carrying a machine-readable failure.
 */
internal object SubscriptionProblemParser {
    private val json = Json { ignoreUnknownKeys = true }

    fun parse(
        responseStatus: Int,
        contentType: String?,
        headers: Map<String, String>,
        body: ByteArray?
    ): SubscriptionFailure? {
        fun header(name: String): String? = headers.entries
            .firstOrNull { it.key.equals(name, ignoreCase = true) }
            ?.value
            ?.trim()
            ?.takeIf(String::isNotEmpty)

        val jsonObject = body
            ?.takeIf { it.isNotEmpty() && it.size <= MAX_PROBLEM_BYTES }
            ?.toString(Charsets.UTF_8)
            ?.let(::parseJsonObject)
        val detailObject = jsonObject
            ?.get("detail")
            ?.takeIf { it is JsonObject }
            ?.jsonObject
        val extensions = jsonObject
            ?.get("extensions")
            ?.takeIf { it is JsonObject }
            ?.jsonObject

        fun jsonText(vararg names: String): String? =
            sequenceOf(detailObject, extensions, jsonObject)
                .filterNotNull()
                .firstNotNullOfOrNull { source ->
                    names.firstNotNullOfOrNull { name -> source.text(name) }
                }

        fun jsonInt(vararg names: String): Int? =
            sequenceOf(detailObject, extensions, jsonObject)
                .filterNotNull()
                .firstNotNullOfOrNull { source ->
                    names.firstNotNullOfOrNull { name -> source.int(name) }
                }

        fun jsonLong(vararg names: String): Long? =
            sequenceOf(detailObject, extensions, jsonObject)
                .filterNotNull()
                .firstNotNullOfOrNull { source ->
                    names.firstNotNullOfOrNull { name -> source.long(name) }
                }

        val legacyStatus = header(HEADER_LEGACY_STATUS)
        val headerCode = header(HEADER_ERROR_CODE)
        val jsonCode = jsonText("code", "error_code", "errorCode", "reason")
        val code = sequenceOf(headerCode, legacyStatus, jsonCode)
            .filterNotNull()
            .firstOrNull { it.normalizedProblemCode() !in SUCCESS_CODES }

        val encodedMessage = header(HEADER_LEGACY_MESSAGE)
        val headerMessage = encodedMessage?.let(::decodeHeaderMessage)
        val objectDetail = jsonObject?.get("detail")?.takeUnless { it is JsonObject }?.textValue()
        val detail = sequenceOf(
            headerMessage,
            objectDetail,
            jsonText("message", "description")
        )
            .filterNotNull()
            .map(String::safeFailureText)
            .firstOrNull(String::isNotBlank)

        val status = jsonObject?.int("status") ?: responseStatus.takeIf { it > 0 }
        val retryAfter = header("Retry-After")?.toLongOrNull()
            ?: jsonLong("retry_after", "retryAfter", "retry_after_seconds")
        val problem = SubscriptionProblem(
            type = jsonObject?.text("type"),
            title = jsonObject?.text("title"),
            status = status,
            detail = detail,
            instance = jsonObject?.text("instance"),
            code = code,
            limit = header(HEADER_DEVICE_LIMIT)?.toIntOrNull()
                ?: jsonInt("limit", "device_limit", "max_devices"),
            used = header(HEADER_DEVICE_COUNT)?.toIntOrNull()
                ?: jsonInt("used", "device_count", "current_devices"),
            manageUrl = header(HEADER_MANAGE_URL)
                ?: jsonText("manage_url", "manageUrl", "account_url"),
            retryAfterSeconds = retryAfter?.takeIf { it >= 0 }
        )

        val isProblemJson = contentType
            ?.substringBefore(';')
            ?.trim()
            ?.equals(PROBLEM_JSON, ignoreCase = true) == true
        val hasKnownSignal = code != null ||
            isProblemJson ||
            responseStatus !in 200..299
        if (!hasKnownSignal) return null
        return SubscriptionFailure.fromProblem(problem, responseStatus)
    }

    private fun parseJsonObject(raw: String): JsonObject? = runCatching {
        json.parseToJsonElement(raw).jsonObject
    }.getOrNull()

    private fun decodeHeaderMessage(raw: String): String? {
        val encoded = raw.removePrefix("base64:").trim()
        if (encoded.isEmpty() || encoded.length > MAX_HEADER_MESSAGE_CHARS) return null
        val decoded = runCatching { Base64.decode(encoded) }
            .recoverCatching { Base64.UrlSafe.decode(encoded) }
            .getOrNull()
            ?.toString(Charsets.UTF_8)
            ?.safeFailureText()
            ?.takeIf(String::isNotBlank)
        if (decoded != null) return decoded
        return raw
            .safeFailureText()
            .takeIf { value -> value.all { it == ' ' || it.code in 0x21..0x7E } }
            ?.takeIf(String::isNotBlank)
    }

    private fun JsonObject.text(name: String): String? = get(name)?.textValue()

    private fun JsonObject.int(name: String): Int? = get(name)
        ?.runCatching { jsonPrimitive.intOrNull }
        ?.getOrNull()

    private fun JsonObject.long(name: String): Long? = get(name)
        ?.runCatching { jsonPrimitive.longOrNull }
        ?.getOrNull()

    private fun JsonElement.textValue(): String? = runCatching {
        jsonPrimitive.contentOrNull
    }.getOrNull()?.takeIf(String::isNotBlank)

    private const val PROBLEM_JSON = "application/problem+json"
    private const val HEADER_ERROR_CODE = "X-iDrug-Error-Code"
    private const val HEADER_LEGACY_STATUS = "X-iDrug-Sub-Status"
    private const val HEADER_LEGACY_MESSAGE = "X-iDrug-Message"
    private const val HEADER_DEVICE_LIMIT = "X-iDrug-Device-Limit"
    private const val HEADER_DEVICE_COUNT = "X-iDrug-Device-Count"
    private const val HEADER_MANAGE_URL = "X-iDrug-Manage-Url"
    private const val MAX_PROBLEM_BYTES = 64 * 1024
    private const val MAX_HEADER_MESSAGE_CHARS = 8 * 1024
    private val SUCCESS_CODES = setOf("ok", "active", "success")
}

internal fun Throwable.subscriptionFailureRetryability(): SubscriptionFailureRetryability =
    generateSequence(this) { it.cause }
        .filterIsInstance<SubscriptionFailure>()
        .firstOrNull()
        ?.retryability
        ?: SubscriptionFailureRetryability.RETRYABLE

private fun String?.normalizedProblemCode(): String? = this
    ?.trim()
    ?.lowercase()
    ?.replace(Regex("[^a-z0-9]+"), "_")
    ?.trim('_')
    ?.takeIf(String::isNotBlank)

private fun String.safeFailureText(): String = trim()
    .map { character ->
        if (character == '\n' || character == '\r' || character == '\t') ' '
        else if (character.code >= 0x20) character
        else ' '
    }
    .joinToString("")
    .replace(Regex("\\s+"), " ")
    .take(MAX_FAILURE_MESSAGE_CHARS)

private const val MAX_FAILURE_MESSAGE_CHARS = 512
