package pw.idrug.connections.engine.data.network

import android.util.Base64
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import java.util.concurrent.TimeUnit
import pw.idrug.connections.network.withCancellableResponse
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.io.ByteArrayOutputStream
import java.io.InputStream

object SubscriptionFetcher {
    private val client = OkHttpClient.Builder()
        .connectTimeout(15, TimeUnit.SECONDS).readTimeout(20, TimeUnit.SECONDS)
        .callTimeout(30, TimeUnit.SECONDS)
        .followRedirects(false).followSslRedirects(false).build()

    data class Result(
        val configurations: List<ProxyConfiguration>,
        val name: String?,
        val upload: Long?,
        val download: Long?,
        val total: Long?,
        val expire: Long?,
        val description: String? = null,
        val supportUrl: String? = null,
        val websiteUrl: String? = null,
        val announce: String? = null,
        val announceUrl: String? = null,
        val botUrl: String? = null,
        val etag: String?,
        val lastModified: String?,
        val updateIntervalHours: Long?,
        val resources: kotlinx.serialization.json.JsonObject? = null
    )

    data class CacheValidators(
        val etag: String? = null,
        val lastModified: String? = null
    ) {
        val isEmpty: Boolean
            get() = etag.isNullOrBlank() && lastModified.isNullOrBlank()

        /**
         * Validators are representation credentials: never reuse them after the request identity
         * changes, and treat metadata written by older versions (null revision) as unscoped.
         */
        internal fun scopedTo(
            storedIdentityRevision: String?,
            requestIdentityRevision: String
        ): CacheValidators = if (
            !storedIdentityRevision.isNullOrBlank() &&
            storedIdentityRevision == requestIdentityRevision
        ) {
            this
        } else {
            CacheValidators()
        }
    }

    sealed class FetchResult {
        data class Modified(val subscription: Result) : FetchResult()

        data class NotModified(
            val etag: String?,
            val lastModified: String?,
            val updateIntervalHours: Long?
        ) : FetchResult()
    }

    /**
     * Sensitive headers are stripped permanently after the first cross-origin hop. They are not
     * restored if a redirect chain later returns to the original host.
     */
    internal data class RequestScope(
        val sendIdentity: Boolean = true,
        val sendValidators: Boolean = true
    ) {
        fun afterRedirect(from: URL, to: URL): RequestScope =
            if (sendIdentity && sendValidators && sameOrigin(from, to)) {
                this
            } else {
                RequestScope(sendIdentity = false, sendValidators = false)
            }
    }

    suspend fun fetch(
        urlString: String,
        requestIdentity: SubscriptionRequestIdentity,
        validators: CacheValidators = CacheValidators()
    ): FetchResult = withContext(Dispatchers.IO) { withTimeoutOrNull(45_000L) {
        var url = runCatching { URL(urlString) }.getOrNull()
            ?: throw SubscriptionFailure.invalidUrl()
        if (!url.protocol.equals("https", ignoreCase = true) || url.host.isNullOrBlank()) {
            throw SubscriptionFailure.invalidUrl()
        }

        var requestScope = RequestScope()
        var redirectCount = 0
        while (true) {
            var redirect: URL? = null
            val request = Request.Builder().url(url).apply {
                requestHeaders(requestIdentity, validators, requestScope).forEach { (name, value) -> header(name, value) }
            }.build()
            val result = client.newCall(request).withCancellableResponse { response ->
                val connection = SubscriptionResponse(response)
                val responseCode = connection.responseCode
                if (responseCode in REDIRECT_CODES) {
                    if (redirectCount++ >= MAX_REDIRECTS) throw SubscriptionFailure.tooManyRedirects()
                    val location = connection.getHeaderField("Location")
                        ?: throw SubscriptionFailure.unsafeRedirect("Subscription redirect did not include a destination.")
                    val next = runCatching { URL(url, location) }.getOrNull()
                        ?: throw SubscriptionFailure.unsafeRedirect("Subscription redirect destination is invalid.")
                    if (!next.protocol.equals("https", true) || next.host.isBlank())
                        throw SubscriptionFailure.unsafeRedirect("Subscription redirect must use HTTPS.")
                    requestScope = requestScope.afterRedirect(url, next)
                    redirect = next
                    return@withCancellableResponse null
                }
            val responseHeaders = problemHeaders(connection)
            // The deployed legacy endpoint returns HTTP 200 with an empty body and these headers.
            SubscriptionProblemParser.parse(
                responseStatus = HttpURLConnection.HTTP_OK,
                contentType = connection.contentType,
                headers = responseHeaders,
                body = null
            )?.let { throw it }

            if (responseCode == HttpURLConnection.HTTP_NOT_MODIFIED) {
                if (!requestScope.sendValidators || validators.isEmpty) {
                    throw SubscriptionFailure.invalidResponse(
                        "Subscription server returned 304 without a matching cache validator."
                    )
                }
                return@withCancellableResponse FetchResult.NotModified(
                    etag = connection.getHeaderField("ETag") ?: validators.etag,
                    lastModified = connection.getHeaderField("Last-Modified")
                        ?: validators.lastModified,
                    updateIntervalHours = parseUpdateIntervalHours(
                        connection.getHeaderField("profile-update-interval")
                    )
                )
            }

            if (responseCode !in 200..299) {
                val errorBody = readBoundedNetworkResponse(
                    input = connection.errorStream,
                    maxBytes = MAX_PROBLEM_BYTES
                )
                throw SubscriptionProblemParser.parse(
                    responseStatus = responseCode,
                    contentType = connection.contentType,
                    headers = responseHeaders,
                    body = errorBody
                ) ?: SubscriptionFailure.invalidResponse(
                    "Subscription server returned an invalid error response."
                )
            }

            if (!connection.url.protocol.equals("https", ignoreCase = true)) {
                throw SubscriptionFailure.unsafeRedirect(
                    "Subscription response did not use HTTPS."
                )
            }
            val declaredLength = connection.contentLengthLong
            if (declaredLength > MAX_SUBSCRIPTION_BYTES) {
                throw SubscriptionFailure.responseTooLarge()
            }
            val data = try {
                connection.inputStream.use { input ->
                    readBounded(input, MAX_SUBSCRIPTION_BYTES)
                }
            } catch (failure: SubscriptionFailure) {
                throw failure
            } catch (exception: IOException) {
                throw SubscriptionFailure.network(
                    exception.message ?: "Unable to read the subscription.",
                    exception
                )
            }

            SubscriptionProblemParser.parse(
                responseStatus = responseCode,
                contentType = connection.contentType,
                headers = responseHeaders,
                body = data
            )?.let { throw it }

            val profileTitle = parseProfileTitle(connection)
            val userInfo = parseSubscriptionUserInfo(connection)
            val description = parseTextHeader(connection, "profile-description")
            val supportUrl = parseHttpsHeader(connection, "support-url")
            val websiteUrl = parseHttpsHeader(connection, "profile-web-page-url")
                ?: parseHttpsHeader(connection, "homepage")
            val announce = parseTextHeader(connection, "announce")
            val announceUrl = parseHttpsHeader(connection, "announce-url")
            val botUrl = parseHttpsHeader(connection, "bot-url")
                ?: parseHttpsHeader(connection, "telegram-bot-url")
            // A cross-origin response is deliberately not cacheable: its validators must never be
            // sent to the original subscription origin on the next refresh.
            val etag = connection.getHeaderField("ETag").takeIf {
                requestScope.sendValidators
            }
            val lastModified = connection.getHeaderField("Last-Modified").takeIf {
                requestScope.sendValidators
            }
            val updateIntervalHours = parseUpdateIntervalHours(
                connection.getHeaderField("profile-update-interval")
            )

            val bodyString = SubscriptionProfileParser.decodeEnvelope(String(data, Charsets.UTF_8))

            if (bodyString.contains("proxies:")) {
                val result = ClashProxyParser.parse(bodyString)
                if (result.configurations.isEmpty()) throw SubscriptionFailure.noConfigurations()
                return@withCancellableResponse FetchResult.Modified(
                    Result(
                        configurations = result.configurations,
                        name = profileTitle,
                        upload = userInfo.upload,
                        download = userInfo.download,
                        total = userInfo.total,
                        expire = userInfo.expire,
                        description = description,
                        supportUrl = supportUrl,
                        websiteUrl = websiteUrl,
                        announce = announce,
                        announceUrl = announceUrl,
                        botUrl = botUrl,
                        etag = etag,
                        lastModified = lastModified,
                        updateIntervalHours = updateIntervalHours
                    )
                )
            }

            // The response envelope was already decoded above for Clash detection. Do not compact
            // and attempt to decode the complete subscription a second time.
            val document = SubscriptionProfileParser.parseDocument(bodyString)
            val configurations = document.profiles

            if (configurations.isEmpty()) throw SubscriptionFailure.noConfigurations()

            FetchResult.Modified(
                Result(
                    configurations = configurations,
                    resources = document.resources,
                    name = profileTitle,
                    upload = userInfo.upload,
                    download = userInfo.download,
                    total = userInfo.total,
                    expire = userInfo.expire,
                    description = description,
                    supportUrl = supportUrl,
                    websiteUrl = websiteUrl,
                    announce = announce,
                    announceUrl = announceUrl,
                    botUrl = botUrl,
                    etag = etag,
                    lastModified = lastModified,
                    updateIntervalHours = updateIntervalHours
                )
            )
            }
            if (result != null) return@withTimeoutOrNull result
            url = requireNotNull(redirect)
        }
        @Suppress("UNREACHABLE_CODE")
        error("Unreachable subscription response")
    } ?: throw SubscriptionFailure.network("Subscription refresh exceeded its time limit.") }

    /** Header/parser adapter only: socket ownership belongs to withCancellableResponse. */
    private class SubscriptionResponse(private val response: Response) {
        val responseCode get() = response.code
        val url get() = response.request.url.toUrl()
        val contentType get() = response.header("Content-Type")
        val contentLengthLong get() = response.body.contentLength()
        val inputStream get() = response.body.byteStream()
        val errorStream get() = inputStream
        fun getHeaderField(name: String) = response.header(name)
    }

    internal fun requestHeaders(
        requestIdentity: SubscriptionRequestIdentity,
        validators: CacheValidators,
        requestScope: RequestScope
    ): Map<String, String> = buildMap {
        put(
            "User-Agent",
            if (requestScope.sendIdentity) {
                requestIdentity.userAgent
            } else {
                requestIdentity.crossOriginUserAgent
            }
        )
        if (requestScope.sendIdentity) {
            put("X-iDrug-Capabilities", "full-profiles-v1")
            requestIdentity.hwid?.let { put("X-Hwid", it) }
            requestIdentity.deviceOs?.let { put("X-Device-OS", it) }
            requestIdentity.osVersion?.let { put("X-Ver-OS", it) }
            requestIdentity.deviceModel?.let { put("X-Device-Model", it) }
        }
        if (requestScope.sendValidators) {
            validators.etag?.let { put("If-None-Match", it) }
            validators.lastModified?.let { put("If-Modified-Since", it) }
        }
    }

    internal fun sameOrigin(first: URL, second: URL): Boolean =
        first.protocol.equals(second.protocol, ignoreCase = true) &&
            first.host.equals(second.host, ignoreCase = true) &&
            effectivePort(first) == effectivePort(second)

    private fun effectivePort(url: URL): Int =
        url.port.takeIf { it >= 0 } ?: url.defaultPort

    private fun problemHeaders(connection: SubscriptionResponse): Map<String, String> =
        PROBLEM_HEADER_NAMES.mapNotNull { name ->
            connection.getHeaderField(name)?.let { value -> name to value }
        }.toMap()

    private fun readBoundedNetworkResponse(input: InputStream?, maxBytes: Int): ByteArray? {
        if (input == null) return null
        return try {
            input.use { readBounded(it, maxBytes) }
        } catch (failure: SubscriptionFailure) {
            throw failure
        } catch (exception: IOException) {
            throw SubscriptionFailure.network(
                exception.message ?: "Unable to read the server error.",
                exception
            )
        }
    }

    private fun readBounded(input: InputStream, maxBytes: Int): ByteArray {
        val output = ByteArrayOutputStream()
        val buffer = ByteArray(DEFAULT_BUFFER_SIZE)
        var total = 0
        while (true) {
            val read = input.read(buffer)
            if (read < 0) break
            total += read
            if (total > maxBytes) {
                throw SubscriptionFailure.responseTooLarge()
            }
            output.write(buffer, 0, read)
        }
        return output.toByteArray()
    }

    private fun parseProfileTitle(connection: SubscriptionResponse): String? {
        val decoded = parseTextHeader(connection, "profile-title")
        // Servers commonly send an empty `Profile-Title: base64:` for unnamed
        // subscriptions. Treat blank results as missing so the call site falls
        // back to the URL host instead of an empty string.
        return decoded?.takeIf { it.isNotBlank() }
    }

    private fun parseTextHeader(connection: SubscriptionResponse, name: String): String? {
        val value = connection.getHeaderField(name)?.trim()?.takeIf(String::isNotEmpty)
            ?: return null
        val decoded = if (value.startsWith("base64:", ignoreCase = true)) {
            runCatching {
                String(
                    Base64.decode(value.substringAfter(':'), Base64.DEFAULT),
                    Charsets.UTF_8
                )
            }.getOrNull()
        } else {
            value
        }
        return decoded?.trim()?.takeIf(String::isNotEmpty)
    }

    internal fun parseUpdateIntervalHours(value: String?): Long? =
        value?.trim()?.toLongOrNull()?.takeIf { it > 0 }

    private const val MAX_SUBSCRIPTION_BYTES = 4 * 1024 * 1024
    private const val MAX_PROBLEM_BYTES = 64 * 1024
    private const val MAX_REDIRECTS = 5
    private val PROBLEM_HEADER_NAMES = listOf(
        "X-iDrug-Error-Code",
        "X-iDrug-Sub-Status",
        "X-iDrug-Message",
        "X-iDrug-Device-Limit",
        "X-iDrug-Device-Count",
        "X-iDrug-Manage-Url",
        "Retry-After"
    )
    private val REDIRECT_CODES = setOf(
        HttpURLConnection.HTTP_MOVED_PERM,
        HttpURLConnection.HTTP_MOVED_TEMP,
        HttpURLConnection.HTTP_SEE_OTHER,
        307,
        308
    )

    data class UserInfo(
        val upload: Long? = null,
        val download: Long? = null,
        val total: Long? = null,
        val expire: Long? = null
    )

    private fun parseSubscriptionUserInfo(connection: SubscriptionResponse): UserInfo {
        val value = connection.getHeaderField("subscription-userinfo") ?: return UserInfo()

        var upload: Long? = null
        var download: Long? = null
        var total: Long? = null
        var expire: Long? = null

        for (part in value.split(";")) {
            val trimmed = part.trim()
            val kv = trimmed.split("=", limit = 2)
            if (kv.size != 2) continue
            val key = kv[0].trim()
            val v = kv[1].trim()

            when (key) {
                "upload" -> upload = v.toLongOrNull()
                "download" -> download = v.toLongOrNull()
                "total" -> total = v.toLongOrNull()
                "expire" -> expire = v.toLongOrNull()?.let { timestamp ->
                    if (timestamp > 32_000_000_000L) timestamp else timestamp * 1000L
                }
            }
        }

        return UserInfo(upload, download, total, expire)
    }

    private fun parseHttpsHeader(connection: SubscriptionResponse, name: String): String? =
        connection.getHeaderField(name)
            ?.trim()
            ?.takeIf(String::isNotEmpty)
            ?.takeIf { value ->
                runCatching { URL(value) }.getOrNull()?.let { url ->
                    url.protocol.equals("https", ignoreCase = true) && url.host.isNotBlank()
                } == true
            }
}
