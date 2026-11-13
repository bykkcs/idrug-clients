package pw.idrug.connections

import android.Manifest
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import com.google.firebase.messaging.FirebaseMessagingService
import com.google.firebase.messaging.RemoteMessage
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import pw.idrug.connections.auth.NativeGoogleAuth
import pw.idrug.connections.home.HomeActivity
import pw.idrug.connections.notifications.NotificationChannels
import pw.idrug.connections.storage.IDrugPreferences
import pw.idrug.connections.util.runCatchingPreservingCancellation

class MyFirebaseMessagingService : FirebaseMessagingService() {
    override fun onNewToken(token: String) {
        super.onNewToken(token)
        if (!pw.idrug.connections.play.PlayPushNotifications.enabled(this) ||
            !pw.idrug.connections.play.PlayPushNotifications.hasPermission(this) ||
            !pw.idrug.connections.play.PlayPushNotifications.isolated(this)) return
        Application.getCoroutineScope().launch(Dispatchers.IO) {
            runCatchingPreservingCancellation {
                NativeGoogleAuth(applicationContext).refreshBackendDeviceToken(token)
            }
        }
    }

    override fun onMessageReceived(remoteMessage: RemoteMessage) {
        super.onMessageReceived(remoteMessage)
        val settings = getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
        if (!pw.idrug.connections.play.PlayPushNotifications.enabled(this)) return
        // Only explicitly marked service messages. Background notification
        // payloads must also be excluded at the server (they bypass this method).
        if (remoteMessage.notification != null ||
            remoteMessage.data["channel"] != "googleplay" ||
            remoteMessage.data["type"] !in setOf("subscription", "payment", "account")) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) return

        NotificationChannels.create(this)
        val appName = getString(R.string.app_name)
        val title = (remoteMessage.notification?.title ?: remoteMessage.data["title"])
            ?.takeIf { it.isNotBlank() && !it.equals(appName, ignoreCase = true) }
            ?: getString(R.string.push_notification_default_title)
        val body = remoteMessage.notification?.body
            ?: remoteMessage.data["body"]
            ?: return
        val openAccount = remoteMessage.data["destination"] == "account" ||
            remoteMessage.data["type"] in setOf("subscription", "payment", "account")
        val contentIntent = PendingIntent.getActivity(
            this,
            20,
            Intent(this, HomeActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP
                putExtra(HomeActivity.EXTRA_OPEN_ACCOUNT, openAccount)
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val notification = NotificationCompat.Builder(this, NotificationChannels.ACCOUNT)
            .setSmallIcon(R.drawable.ic_tile)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(NotificationCompat.BigTextStyle().bigText(body))
            .setContentIntent(contentIntent)
            .setAutoCancel(true)
            .setCategory(NotificationCompat.CATEGORY_STATUS)
            .build()
        val notificationId = remoteMessage.messageId?.hashCode()
            ?: (System.currentTimeMillis() and Int.MAX_VALUE.toLong()).toInt()
        NotificationManagerCompat.from(this).notify(notificationId, notification)
    }

}
