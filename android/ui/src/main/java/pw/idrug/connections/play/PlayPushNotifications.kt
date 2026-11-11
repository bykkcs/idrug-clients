package pw.idrug.connections.play

import android.content.Context
import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat
import com.google.firebase.messaging.FirebaseMessaging
import com.google.android.gms.tasks.Task
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeout
import pw.idrug.connections.Application
import pw.idrug.connections.storage.IDrugPreferences
import pw.idrug.connections.util.runCatchingPreservingCancellation

object PlayPushNotifications {
    private val mutex = Mutex()

    fun enabled(context: Context): Boolean = context.getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
        .getBoolean("playPushConsent", true)

    fun hasPermission(context: Context): Boolean =
        Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED

    fun setEnabled(context: Context, enabled: Boolean) {
        context.getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE).edit()
            .putBoolean("playPushConsent", enabled).apply()
        initialize(context)
    }

    /** Retire the old sideload token before a Play install can receive push.
     * A fresh token cannot inherit old promotional topic subscriptions. */
    fun initialize(context: Context) {
        FirebaseMessaging.getInstance().isAutoInitEnabled = false
        Application.getCoroutineScope().launch(Dispatchers.IO) {
            runCatchingPreservingCancellation {
                withTimeout(15_000L) { mutex.withLock { prepare(context) } }
            }
        }
    }

    suspend fun currentToken(context: Context): String? = withTimeout(15_000L) {
        mutex.withLock {
            if (!enabled(context) || !hasPermission(context)) return@withLock null
            prepare(context)
            FirebaseMessaging.getInstance().token.awaitResult().takeIf { enabled(context) }
        }
    }

    fun isolated(context: Context): Boolean = context.getSharedPreferences(
        IDrugPreferences.ENGINE, Context.MODE_PRIVATE
    ).getBoolean("playPushTokenIsolatedV1", false)

    private suspend fun prepare(context: Context) {
        val messaging = FirebaseMessaging.getInstance()
        messaging.isAutoInitEnabled = false
        if (!isolated(context)) {
            messaging.deleteToken().awaitResult()
            check(context.getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
                .edit().putBoolean("playPushTokenIsolatedV1", true).commit())
        }
        if (enabled(context) && hasPermission(context)) messaging.isAutoInitEnabled = true
        else messaging.deleteToken().awaitResult()
    }

    private suspend fun <T> Task<T>.awaitResult(): T = suspendCancellableCoroutine { continuation ->
        addOnSuccessListener { if (continuation.isActive) continuation.resume(it) }
        addOnFailureListener { if (continuation.isActive) continuation.resumeWithException(it) }
        addOnCanceledListener { continuation.cancel() }
    }
}
