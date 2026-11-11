package pw.idrug.connections.play

import android.content.Context
import com.google.android.gms.tasks.Task
import com.google.android.play.core.integrity.IntegrityManagerFactory
import com.google.android.play.core.integrity.StandardIntegrityManager.PrepareIntegrityTokenRequest
import com.google.android.play.core.integrity.StandardIntegrityManager.StandardIntegrityTokenRequest
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** One request on an explicit purchase attempt. No startup warming or background polling. */
class PlayIntegrityProof(context: Context) {
    private val manager = IntegrityManagerFactory.createStandard(context.applicationContext)

    suspend fun create(requestHash: String): String? = withContext(Dispatchers.Main.immediate) {
        withTimeoutOrNull(20_000L) {
            val provider = manager.prepareIntegrityToken(
                PrepareIntegrityTokenRequest.builder()
                    .setCloudProjectNumber(1075697493779L).build()
            ).awaitResult()
            provider.request(StandardIntegrityTokenRequest.builder()
                .setRequestHash(requestHash).build()).awaitResult().token()
        }
    }

    private suspend fun <T> Task<T>.awaitResult(): T = suspendCancellableCoroutine { continuation ->
        addOnSuccessListener { if (continuation.isActive) continuation.resume(it) }
        addOnFailureListener { if (continuation.isActive) continuation.resumeWithException(it) }
        addOnCanceledListener { continuation.cancel() }
    }
}
