package pw.idrug.connections.play

import android.content.Context
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.Json
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.R
import pw.idrug.connections.network.readUtf8Limited
import pw.idrug.connections.network.withCancellableResponse
import pw.idrug.connections.util.runCatchingPreservingCancellation
import java.util.concurrent.TimeUnit

/**
 * Dedicated Play endpoints are intentionally required. Never fall back to /api/pay:
 * the server must authenticate the account and consume a one-use grant.
 * Country visibility has a bounded cache and retry policy; the payment
 * action independently obtains a fresh country-bound Integrity grant.
 */
class PlayPaymentGateway(context: Context, httpClient: OkHttpClient) {
    private val context = context.applicationContext
    private val countryResolver by lazy { PlayCountryResolver(context) }
    private val integrityProof by lazy { PlayIntegrityProof(context) }
    private val mutex = Mutex()
    private val client = httpClient.newBuilder()
        .followRedirects(false).followSslRedirects(false)
        .callTimeout(15, TimeUnit.SECONDS).build()
    private val json = Json { ignoreUnknownKeys = true }

    suspend fun paymentVisible(token: String): PaymentVisibility = runCatchingPreservingCancellation {
        val country = countryResolver.query()
        if (!PlayPaymentPolicy.validPlayCountry(country)) return@runCatchingPreservingCancellation PaymentVisibility.UNAVAILABLE
        if (!PlayPaymentPolicy.purchaseCountryAllowed(country)) return@runCatchingPreservingCancellation PaymentVisibility.DENIED
        val response = post(token, "/api/v1/app/android/play/visibility",
            JSONObject().put("playCountry", country).put("channel", "googleplay"))
        if (response.optInt("policyVersion") != PlayPaymentPolicy.VERSION ||
            response.optString("playCountry") != country || !response.has("visible")) {
            PaymentVisibility.UNAVAILABLE
        } else if (response.getBoolean("visible")) PaymentVisibility.VISIBLE else PaymentVisibility.DENIED
    }.getOrDefault(PaymentVisibility.UNAVAILABLE)

    suspend fun createPayment(token: String, days: Int, promoCode: String = ""): JSONObject = mutex.withLock {
        require(days in 1..3660)
        require(promoCode.length <= 64)
        // Each action still requires a fresh authenticated, one-use server grant.
        val permit = decision(token) ?: error(context.getString(R.string.play_payment_unavailable))
        currentCoroutineContext().ensureActive()
        post(
            token, "/api/v1/app/android/play/payments",
            JSONObject()
                .put("authorization", permit.authorization)
                .put("requestId", permit.requestId)
                .put("duration", days)
                .put("promoCode", promoCode.trim())
                .put("productId", BuildConfig.PRODUCT_ID)
                .put("channel", "googleplay")
        )
    }

    suspend fun telegramBinding(token: String): JSONObject = mutex.withLock {
        val permit = decision(token) ?: error(context.getString(R.string.play_payment_unavailable))
        currentCoroutineContext().ensureActive()
        post(token, "/api/v1/app/android/play/telegram-binding", JSONObject()
            .put("authorization", permit.authorization)
            .put("requestId", permit.requestId)
            .put("channel", "googleplay"))
    }

    private suspend fun decision(token: String): PlayPaymentDecision? {
        val requestId = UUID.randomUUID().toString()
        var country: String? = null
        val body = JSONObject()
            .put("requestId", requestId)
            .put("packageName", BuildConfig.APPLICATION_ID)
            .put("versionCode", BuildConfig.VERSION_CODE)
            .put("channel", "googleplay")
        if (PlayPaymentPolicy.ENFORCE_ELIGIBILITY) {
            if (!backendEnabled(token)) return null
            country = countryResolver.query()
            if (!PlayPaymentPolicy.purchaseCountryAllowed(country)) return null
            val proof = integrityProof.create(PlayPaymentProof.requestHash(
                token, requestId, country!!, BuildConfig.VERSION_CODE
            )) ?: return null
            body.put("playCountry", country).put("integrityToken", proof)
        }
        val response = post(
            token, "/api/v1/app/android/play/payment-policy",
            body
        )
        val result = json.decodeFromString<PlayPaymentDecision>(response.toString())
        return result.takeIf { PlayPaymentPolicy.accepts(country, requestId, it) }
    }

    private suspend fun backendEnabled(token: String): Boolean {
        val response = post(token, "/api/v1/app/android/play/config", null)
        return response.optInt("policyVersion") == 1 &&
            response.optBoolean("paymentsEnabled", false) &&
            response.optString("cloudProjectNumber") == "1075697493779"
    }

    private suspend fun post(token: String, path: String, body: JSONObject?): JSONObject =
        withContext(Dispatchers.IO) {
            val request = Request.Builder()
                .url(BuildConfig.API_BASE_URL + path)
                .header("Authorization", "Bearer $token")
                .header("X-iDrug-Channel", "googleplay")
                .apply {
                    if (body == null) get()
                    else post(body.toString().toRequestBody("application/json".toMediaType()))
                }
                .build()
            client.newCall(request).withCancellableResponse {
                val raw = it.body.readUtf8Limited(64 * 1024)
                if (!it.isSuccessful) {
                    val detail = runCatching { JSONObject(raw).optString("detail") }.getOrNull()
                    error(detail?.takeIf(String::isNotBlank) ?: context.getString(R.string.play_payment_unavailable))
                }
                JSONObject(raw)
            }
        }
}
