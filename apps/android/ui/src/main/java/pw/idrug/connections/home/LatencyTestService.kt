package pw.idrug.connections.home

import android.Manifest
import android.app.Notification
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import pw.idrug.connections.Application
import pw.idrug.connections.R
import pw.idrug.connections.notifications.NotificationChannels

/** Keeps a user-started latency sweep alive and mirrors progress into a standard notification. */
class LatencyTestService : Service() {
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val coordinator: LatencyTestCoordinator
        get() = Application.getLatencyTestCoordinator()
    private var observationJob: Job? = null
    private var terminalHandled = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_CANCEL) {
            coordinator.cancelAll()
            return START_NOT_STICKY
        }

        val sweep = coordinator.state.value.sweep
        if (sweep?.running != true) {
            stopSelfResult(startId)
            return START_NOT_STICKY
        }

        startForeground(NOTIFICATION_ID, runningNotification(sweep))
        if (observationJob?.isActive != true) {
            observationJob = serviceScope.launch {
                coordinator.state
                    .map { snapshot: LatencyTestSnapshot -> snapshot.sweep }
                    .distinctUntilChanged()
                    .collect { currentSweep ->
                        if (currentSweep?.running == true) {
                            updateProgressNotification(runningNotification(currentSweep))
                        } else {
                            finishAndRemoveNotification()
                        }
                    }
            }
        }
        return START_NOT_STICKY
    }

    private fun updateProgressNotification(notification: Notification) {
        val permissionGranted = Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU ||
            ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS
            ) == PackageManager.PERMISSION_GRANTED
        if (!permissionGranted) return

        try {
            NotificationManagerCompat.from(this).notify(NOTIFICATION_ID, notification)
        } catch (_: SecurityException) {
            // Permission may be revoked between the check and the notify call.
        }
    }

    private fun runningNotification(sweep: LatencySweepUiState): Notification {
        val total = sweep.total.coerceAtLeast(1)
        val completed = sweep.completed.coerceIn(0, total)

        return baseBuilder()
            .setContentTitle(getString(R.string.configuration_testing_all))
            .setContentText(
                getString(R.string.configuration_test_progress, sweep.completed, sweep.total)
            )
            .setProgress(total, completed, false)
            .setOngoing(true)
            .addAction(
                R.drawable.ic_tile,
                getString(R.string.configuration_stop_tests),
                cancelPendingIntent()
            )
            .build()
    }

    private fun finishAndRemoveNotification() {
        if (terminalHandled) return
        terminalHandled = true
        stopForeground(STOP_FOREGROUND_REMOVE)
        NotificationManagerCompat.from(this).cancel(NOTIFICATION_ID)
        stopSelf()
    }

    private fun baseBuilder(): NotificationCompat.Builder =
        NotificationCompat.Builder(this, NotificationChannels.LATENCY_TEST)
            .setSmallIcon(R.drawable.ic_tile)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setOnlyAlertOnce(true)
            .setLocalOnly(true)
            .setContentIntent(contentPendingIntent())

    private fun contentPendingIntent(): PendingIntent = PendingIntent.getActivity(
        this,
        CONTENT_REQUEST_CODE,
        Intent(this, HomeActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
        },
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
    )

    private fun cancelPendingIntent(): PendingIntent = PendingIntent.getService(
        this,
        CANCEL_REQUEST_CODE,
        Intent(this, LatencyTestService::class.java).setAction(ACTION_CANCEL),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
    )

    override fun onDestroy() {
        if (!terminalHandled && coordinator.state.value.sweep?.running == true) {
            coordinator.cancelAll()
        }
        serviceScope.cancel()
        super.onDestroy()
    }

    companion object {
        private const val ACTION_START = "pw.idrug.connections.action.START_LATENCY_TEST"
        private const val ACTION_CANCEL = "pw.idrug.connections.action.CANCEL_LATENCY_TEST"
        private const val NOTIFICATION_ID = 0x1D7A
        private const val CONTENT_REQUEST_CODE = 0x1D7B
        private const val CANCEL_REQUEST_CODE = 0x1D7C
        fun start(context: Context) {
            ContextCompat.startForegroundService(
                context,
                Intent(context, LatencyTestService::class.java).setAction(ACTION_START)
            )
        }
    }
}
