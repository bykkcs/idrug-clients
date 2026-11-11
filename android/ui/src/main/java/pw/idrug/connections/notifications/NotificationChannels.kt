package pw.idrug.connections.notifications

import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.os.Build
import pw.idrug.connections.R
import pw.idrug.connections.storage.IDrugPreferences

object NotificationChannels {
    const val CONNECTION = "idrug_connection"
    const val ACCOUNT = "idrug_account"
    const val LATENCY_TEST = "idrug_latency_test"

    fun create(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java)
        manager.createNotificationChannels(
            listOf(
                NotificationChannel(
                    CONNECTION,
                    context.getString(R.string.vpn_channel_name),
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = context.getString(R.string.vpn_channel_description)
                    setShowBadge(false)
                },
                NotificationChannel(
                    ACCOUNT,
                    context.getString(R.string.push_channel_name),
                    NotificationManager.IMPORTANCE_DEFAULT
                ).apply {
                    description = context.getString(R.string.push_channel_description)
                },
                NotificationChannel(
                    LATENCY_TEST,
                    context.getString(R.string.latency_channel_name),
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = context.getString(R.string.latency_channel_description)
                    setShowBadge(false)
                }
            )
        )
        // Old development builds used these user-visible names. They are safe
        // to remove after the replacement channels have been created.
        manager.deleteNotificationChannel(IDrugPreferences.legacyChannelId("_vpn"))
        manager.deleteNotificationChannel("fcm_default_channel")
        manager.deleteNotificationChannel("connection_status")
    }
}
