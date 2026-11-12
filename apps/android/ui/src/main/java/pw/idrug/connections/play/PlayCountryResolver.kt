package pw.idrug.connections.play

import android.content.Context
import com.android.billingclient.api.BillingClient
import com.android.billingclient.api.BillingClientStateListener
import com.android.billingclient.api.BillingResult
import com.android.billingclient.api.GetBillingConfigParams
import com.android.billingclient.api.PendingPurchasesParams
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.coroutines.resume
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

/** One-shot country lookup. No purchase flow, polling, logging or persistence. */
class PlayCountryResolver(context: Context) {
    private val context = context.applicationContext

    suspend fun query(): String? = withContext(Dispatchers.Main.immediate) {
        withTimeoutOrNull(8_000L) {
            val client = BillingClient.newBuilder(context)
                .setListener { _, _ -> }
                .enablePendingPurchases(
                    PendingPurchasesParams.newBuilder().enableOneTimeProducts().build()
                )
                .build()
            try {
                val ready = suspendCancellableCoroutine { continuation ->
                    val completed = AtomicBoolean()
                    fun finish(value: Boolean) {
                        if (completed.compareAndSet(false, true) && continuation.isActive) {
                            continuation.resume(value)
                        }
                    }
                    continuation.invokeOnCancellation { completed.set(true) }
                    client.startConnection(object : BillingClientStateListener {
                        override fun onBillingSetupFinished(result: BillingResult) {
                            finish(result.responseCode == BillingClient.BillingResponseCode.OK)
                        }
                        override fun onBillingServiceDisconnected() { finish(false) }
                    })
                }
                if (!ready) return@withTimeoutOrNull null
                suspendCancellableCoroutine { continuation ->
                    val completed = AtomicBoolean()
                    continuation.invokeOnCancellation { completed.set(true) }
                    client.getBillingConfigAsync(GetBillingConfigParams.newBuilder().build()) { result, config ->
                        if (completed.compareAndSet(false, true) && continuation.isActive) {
                            continuation.resume(
                                config?.countryCode.takeIf {
                                    result.responseCode == BillingClient.BillingResponseCode.OK
                                }
                            )
                        }
                    }
                }
            } finally {
                client.endConnection()
            }
        }
    }
}
