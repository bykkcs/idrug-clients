package pw.idrug.connections.auth

import android.app.Activity
import android.content.Context
import android.net.Uri
import android.util.Base64
import androidx.credentials.ClearCredentialStateRequest
import androidx.credentials.CredentialManager
import androidx.credentials.CustomCredential
import androidx.credentials.GetCredentialRequest
import androidx.credentials.exceptions.NoCredentialException
import com.google.android.gms.tasks.Task
import com.google.android.libraries.identity.googleid.GetSignInWithGoogleOption
import com.google.android.libraries.identity.googleid.GoogleIdTokenCredential
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.auth.GoogleAuthProvider
import com.google.firebase.messaging.FirebaseMessaging
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import org.json.JSONObject
import pw.idrug.connections.Application
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.R
import pw.idrug.connections.network.readUtf8Limited
import pw.idrug.connections.network.withCancellableResponse
import pw.idrug.connections.home.accountSessionFingerprint
import pw.idrug.connections.home.mayRebindCachedAccountSession
import pw.idrug.connections.util.runCatchingPreservingCancellation
import java.security.SecureRandom
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.suspendCancellableCoroutine

/** Native Google → Firebase → iDrug session exchange. No browser callback is used. */
class NativeGoogleAuth(private val context: Context) {
    private val credentialManager = CredentialManager.create(context)
    private val firebaseAuth = FirebaseAuth.getInstance()
    private val tokenStore = SecureTokenStore(context)

    data class Session(
        val jwt: String,
        val displayName: String,
        val photoUrl: String?,
        val email: String?,
        val principalId: String,
    )

    suspend fun signIn(activity: Activity): Session {
        val serverClientId = resolveWebClientId()
        val googleOption = GetSignInWithGoogleOption.Builder(serverClientId)
            .setNonce(generateNonce())
            .build()
        val credentialResult = try {
            credentialManager.getCredential(
                context = activity,
                request = GetCredentialRequest.Builder()
                    .addCredentialOption(googleOption)
                    .build()
            )
        } catch (failure: NoCredentialException) {
            throw IllegalStateException(context.getString(R.string.google_sign_in_failed), failure)
        }
        val custom = credentialResult.credential as? CustomCredential
            ?: error("Google did not return a supported credential")
        require(custom.type == GoogleIdTokenCredential.TYPE_GOOGLE_ID_TOKEN_CREDENTIAL) {
            "Google returned an unexpected credential type"
        }
        val googleCredential = GoogleIdTokenCredential.createFrom(custom.data)
        val firebaseCredential = GoogleAuthProvider.getCredential(googleCredential.idToken, null)
        val authResult = firebaseAuth.signInWithCredential(firebaseCredential).awaitResult()
        val user = authResult.user ?: error("Firebase did not return a user")
        val firebaseIdToken = user.getIdToken(true).awaitResult().getToken()
            ?: error("Firebase did not return an ID token")
        val exchange = exchangeFirebaseToken(firebaseIdToken, currentFcmToken())
        val session = Session(
            jwt = exchange.jwt,
            displayName = user.displayName ?: user.email ?: googleCredential.displayName.orEmpty(),
            photoUrl = user.photoUrl?.toString() ?: googleCredential.profilePictureUri?.toString(),
            email = user.email ?: googleCredential.id,
            principalId = exchange.userId?.let { "idrug:$it" } ?: "firebase:${user.uid}",
        )
        withContext(Dispatchers.IO) { persist(session) }
        return session
    }

    suspend fun signOut() {
        firebaseAuth.signOut()
        // Invalidate the incarnation before any cancellable provider cleanup.
        withContext(NonCancellable + Dispatchers.IO) { tokenStore.clearAll() }
        runCatchingPreservingCancellation {
            credentialManager.clearCredentialState(ClearCredentialStateRequest())
        }
    }

    /** Re-registers a refreshed FCM token without showing Google UI again. */
    suspend fun refreshBackendDeviceToken(fcmToken: String) {
        if (!pw.idrug.connections.play.PlayPushNotifications.enabled(context)) return
        val user = firebaseAuth.currentUser ?: return
        val expectedSession = withContext(Dispatchers.IO) { tokenStore.snapshot() } ?: return
        val firebaseIdToken = user.getIdToken(true).awaitResult().getToken() ?: return
        val exchange = exchangeFirebaseToken(firebaseIdToken, fcmToken)
        withContext(Dispatchers.IO) {
            if (firebaseAuth.currentUser?.uid != user.uid ||
                !pw.idrug.connections.play.PlayPushNotifications.enabled(context)) return@withContext
            val oldToken = expectedSession.token
            val uiPrefs = pw.idrug.connections.storage.EncryptedStringPreferences.accountUi(context)
            val rebindCache = mayRebindCachedAccountSession(
                oldToken,
                uiPrefs.getString("last_account_session_fingerprint", null),
                uiPrefs.getString("last_account_id", null),
                exchange.userId
            )
            if (!tokenStore.renew(expectedSession, exchange.jwt,
                    exchange.userId?.let { "idrug:$it" } ?: expectedSession.principalId ?: "firebase:${user.uid}",
                    verifiedLegacyContinuity = rebindCache)) return@withContext
            if (rebindCache) uiPrefs.edit()
                .putString("last_account_session_fingerprint", accountSessionFingerprint(exchange.jwt))
                .apply()
        }
    }

    private data class AuthExchange(val jwt: String, val userId: String?)

    private fun resolveWebClientId(): String =
        context.getString(R.string.default_web_client_id)
            .trim()
            .takeIf(String::isNotBlank)
            ?: error(context.getString(R.string.firebase_oauth_not_configured))

    private suspend fun exchangeFirebaseToken(
        idToken: String,
        fcmToken: String?
    ): AuthExchange = withContext(Dispatchers.IO) {
        val payload = JSONObject()
            .put("idToken", idToken)
            .put("redirect", "android")
            .put("platform", "android")
            .put("channel", BuildConfig.DISTRIBUTION_CHANNEL)
            .put("packageName", BuildConfig.APPLICATION_ID)
            .put("versionCode", BuildConfig.VERSION_CODE)
            .apply {
                fcmToken?.takeIf(String::isNotBlank)?.let { put("fcmToken", it) }
            }
            .toString()
        val requestBuilder = Request.Builder()
            .url("${BuildConfig.API_BASE_URL}/auth/firebase")
            .post(payload.toRequestBody(JSON_MEDIA_TYPE))
        tokenStore.get()
            ?.takeIf(String::isNotBlank)
            ?.let { requestBuilder.header("Authorization", "Bearer $it") }
        val request = requestBuilder.build()
        Application.getHttpClient().newCall(request).withCancellableResponse { response ->
            val body = response.body.readUtf8Limited(MAX_AUTH_RESPONSE_BYTES)
            if (!response.isSuccessful) {
                val detail = runCatching {
                    JSONObject(body).optString("detail").ifBlank {
                        JSONObject(body).optString("error")
                    }
                }.getOrNull()
                error(detail?.takeIf { it.isNotBlank() } ?: "iDrug rejected Google sign-in (${response.code})")
            }
            val json = JSONObject(body)
            val jwt = json.optString("jwt").takeIf { it.isNotBlank() }
                ?: json.optString("redirect").takeIf { it.isNotBlank() }
                    ?.let(Uri::parse)
                    ?.getQueryParameter("jwt")
                ?: error("iDrug did not return an account token")
            AuthExchange(jwt, json.optString("user_id").takeIf(String::isNotBlank))
        }
    }

    private suspend fun currentFcmToken(): String? = runCatchingPreservingCancellation {
        if (pw.idrug.connections.play.PlayPushNotifications.enabled(context)) {
            pw.idrug.connections.play.PlayPushNotifications.currentToken(context)
        } else null
    }.getOrNull()

    private fun persist(session: Session) {
        context.getSharedPreferences(AUTH_PREFS, Context.MODE_PRIVATE).edit().apply {
            putString("username", session.displayName)
            session.photoUrl?.let { putString("photo_url", it) }
            session.email?.let { putString("email", it) }
            putString("auth_provider", "google")
        }.commit()
        check(tokenStore.set(session.jwt, session.principalId)) { "Не удалось безопасно сохранить сессию" }
    }

    private fun generateNonce(): String {
        val bytes = ByteArray(32).also(SecureRandom()::nextBytes)
        return Base64.encodeToString(
            bytes,
            Base64.NO_WRAP or Base64.URL_SAFE or Base64.NO_PADDING
        )
    }

    private suspend fun <T> Task<T>.awaitResult(): T = suspendCancellableCoroutine { continuation ->
        addOnCompleteListener { task ->
            when {
                task.isSuccessful -> continuation.resume(task.result)
                task.exception != null -> continuation.resumeWithException(task.exception!!)
                else -> continuation.resumeWithException(IllegalStateException("Google sign-in was cancelled"))
            }
        }
    }

    private companion object {
        const val AUTH_PREFS = "auth"
        const val MAX_AUTH_RESPONSE_BYTES = 1024 * 1024
        val JSON_MEDIA_TYPE = "application/json; charset=utf-8".toMediaType()
    }
}
