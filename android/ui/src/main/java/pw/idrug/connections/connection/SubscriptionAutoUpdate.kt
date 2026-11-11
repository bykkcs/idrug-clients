package pw.idrug.connections.connection

import android.content.Context
import android.content.Intent
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import pw.idrug.connections.Application
import pw.idrug.connections.engine.data.network.SubscriptionFailureRetryability
import pw.idrug.connections.engine.data.network.subscriptionFailureRetryability
import pw.idrug.connections.util.runCatchingPreservingCancellation
import pw.idrug.connections.storage.IDrugPreferences

object SubscriptionAutoUpdateScheduler {
    const val PREFERENCE_KEY = "autoUpdateSubscriptions"
    const val ACTION_SUBSCRIPTIONS_UPDATED =
        "pw.idrug.connections.action.SUBSCRIPTIONS_UPDATED"

    private const val UNIQUE_WORK_NAME = "external-subscriptions-periodic-update"
    fun configure(context: Context, enabled: Boolean) {
        val workManager = WorkManager.getInstance(context.applicationContext)
        if (!enabled) {
            workManager.cancelUniqueWork(UNIQUE_WORK_NAME)
            return
        }

        val preferences = context.getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
        val intervalHours = SubscriptionRefreshPolicy.interval(
            preferences.getInt(SubscriptionRefreshPolicy.INTERVAL_KEY, 1)
        ).toLong()
        val request = PeriodicWorkRequestBuilder<SubscriptionAutoUpdateWorker>(
            intervalHours,
            TimeUnit.HOURS
        )
            .setInitialDelay(intervalHours, TimeUnit.HOURS)
            .setConstraints(
                Constraints.Builder()
                    .setRequiredNetworkType(NetworkType.CONNECTED)
                    .setRequiresBatteryNotLow(preferences.getBoolean(SubscriptionRefreshPolicy.LOW_BATTERY_KEY, true))
                    .build()
            )
            .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 15L, TimeUnit.MINUTES)
            .build()

        workManager.enqueueUniquePeriodicWork(
            UNIQUE_WORK_NAME,
            ExistingPeriodicWorkPolicy.UPDATE,
            request
        )
    }
}

class SubscriptionAutoUpdateWorker(
    appContext: Context,
    workerParameters: WorkerParameters
) : CoroutineWorker(appContext, workerParameters) {
    override suspend fun doWork(): Result {
        val repository = Application.getConnectionRepository()
        val subscriptions = repository.externalSubscriptionsDueForAutomaticRefresh()
        if (subscriptions.isEmpty()) return Result.success()

        var refreshed = 0
        var retryableFailures = 0
        subscriptions.forEach { subscriptionId ->
            currentCoroutineContext().ensureActive()
            runCatchingPreservingCancellation {
                repository.refreshSubscription(subscriptionId)
            }
                .onSuccess { refreshed++ }
                .onFailure { failure ->
                    if (
                        failure.subscriptionFailureRetryability() ==
                        SubscriptionFailureRetryability.RETRYABLE
                    ) {
                        retryableFailures++
                    }
                }
        }

        if (refreshed > 0) {
            applicationContext.sendBroadcast(
                Intent(SubscriptionAutoUpdateScheduler.ACTION_SUBSCRIPTIONS_UPDATED)
                    .setPackage(applicationContext.packageName)
            )
        }

        return if (retryableFailures > 0 && runAttemptCount < MAX_RETRY_ATTEMPTS) {
            Result.retry()
        } else {
            Result.success()
        }
    }

    private companion object {
        const val MAX_RETRY_ATTEMPTS = 2
    }
}
