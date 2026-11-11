package pw.idrug.connections

import android.annotation.SuppressLint
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.drawable.Icon
import android.net.VpnService
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import androidx.core.content.ContextCompat
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import pw.idrug.connections.connection.QuickTilePolicy
import pw.idrug.connections.connection.ConnectionState
import pw.idrug.connections.connection.ProfileSource
import pw.idrug.connections.connection.accountSubscriptionVisible
import pw.idrug.connections.connection.usesServerManagedRouting
import pw.idrug.connections.home.HomeActivity
import pw.idrug.connections.home.verifiedCachedAccountSession

/** Quick Settings control backed only by the iDrug proxy engine. */
class QuickTileService : TileService() {
    private var tunnelStateReceiverRegistered = false
    private val tunnelStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            renderTile()
        }
    }

    override fun onStartListening() {
        super.onStartListening()
        registerTunnelStateReceiver()
        renderTile()
    }

    override fun onStopListening() {
        unregisterTunnelStateReceiver()
        super.onStopListening()
    }

    override fun onDestroy() {
        unregisterTunnelStateReceiver()
        super.onDestroy()
    }

    override fun onClick() {
        super.onClick()
        if (isLocked) {
            unlockAndRun { handleUnlockedClick() }
        } else handleUnlockedClick()
    }

    private fun handleUnlockedClick() {
        triggerSystemHaptic()
        val repository = Application.getConnectionRepository()
        val controller = repository.controller
        val appContext = applicationContext
        val refresh: () -> Unit = {
            appContext.sendBroadcast(Intent(ACTION_TUNNEL_STATE_CHANGED).setPackage(appContext.packageName))
        }
        val state = QuickTilePolicy.state(controller.state(), QuickTileOperation.pending, QuickTileOperation.failed)
        when (QuickTilePolicy.action(state)) {
            QuickTilePolicy.Action.STOP -> {
                QuickTileOperation.cancel()
                // Send STOP now, not from a queued IO job which could overtake
                // a later START. Also supersede any old tile preparation token.
                val request = runCatching { controller.requestDisconnect() }.getOrElse { openApp(); return }
                QuickTileOperation.launch(ConnectionState.DISCONNECTING, refresh) {
                    controller.awaitDisconnect(request)
                }
                return
            }
            QuickTilePolicy.Action.WAIT -> {
                renderTile()
                return
            }
            QuickTilePolicy.Action.CONNECT -> Unit
        }

        val cachedAccount = pw.idrug.connections.storage.EncryptedStringPreferences.accountUi(this).let { prefs ->
            verifiedCachedAccountSession(
                Application.getAccountRepository().token(),
                prefs.getString(KEY_LAST_ACCOUNT_SESSION_FINGERPRINT, null),
                prefs.getString(KEY_LAST_ACCOUNT_ID, null),
                prefs.getString(KEY_LAST_ACCOUNT_SUBSCRIPTION_URL, null),
                null
            )
        }
        val profileName = QuickTilePolicy.selectProfile(
            repository.profileStore.lastProfileName,
            repository.profileNames()
        ) { name ->
            if (repository.selectedProfile(name) == null ||
                repository.profileStore.isConnectionBlocked(name)) false
            else {
                val metadata = repository.profileStore.profileMetadata(name)
                metadata?.effectiveSource != ProfileSource.IDRUG_ACCOUNT ||
                    accountSubscriptionVisible(
                        metadata.subscription?.url.orEmpty(),
                        cachedAccount?.userId,
                        cachedAccount?.subscriptionUrl
                    )
            }
        }
        val configuration = profileName?.let(repository::selectedProfile)
        if (configuration == null || !pw.idrug.connections.play.PlayConsentStore.accepted(this) || VpnService.prepare(this) != null) {
            openApp()
            return
        }
        val controllerRevision = controller.commandRevision()
        QuickTileOperation.launch(ConnectionState.CONNECTING, refresh) {
            val selectedLocation = appContext
                .getSharedPreferences(UI_PREFS, Context.MODE_PRIVATE)
                .getString(KEY_SELECTED_LOCATION, null)
            val routing = repository.profileStore.loadRoutingSettings(
                key = selectedLocation?.takeIf { it.startsWith("$profileName::") } ?: profileName,
                legacyProfileName = profileName
            )
            if (!configuration.usesServerManagedRouting()) {
                repository.prepareSmartRouting()
            }
            currentCoroutineContext().ensureActive()
            controller.connect(profileName, configuration, routing, expectedGeneration = controllerRevision)
        }
    }

    private fun registerTunnelStateReceiver() {
        if (tunnelStateReceiverRegistered) return
        ContextCompat.registerReceiver(
            this,
            tunnelStateReceiver,
            IntentFilter(ACTION_TUNNEL_STATE_CHANGED),
            ContextCompat.RECEIVER_NOT_EXPORTED
        )
        tunnelStateReceiverRegistered = true
    }

    private fun unregisterTunnelStateReceiver() {
        if (!tunnelStateReceiverRegistered) return
        runCatching { unregisterReceiver(tunnelStateReceiver) }
        tunnelStateReceiverRegistered = false
    }

    private fun renderTile() {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            MAIN_HANDLER.post(::renderTile)
            return
        }
        // A queued callback can arrive after SystemUI has stopped listening.
        if (!tunnelStateReceiverRegistered) return
        val tile = qsTile ?: return
        val repository = Application.getConnectionRepository()
        val state = QuickTilePolicy.state(repository.controller.state(), QuickTileOperation.pending, QuickTileOperation.failed)
        val selectedName = when (state) {
            ConnectionState.CONNECTED,
            ConnectionState.CONNECTING -> repository.controller.runningProfileName
            else -> repository.profileStore.lastProfileName
        } ?: repository.profileStore.lastProfileName
        val selectedTitle = pw.idrug.connections.vpn.IDrugVpnService.liveInstance
            ?.activeConfigurationName?.takeIf {
                state == ConnectionState.CONNECTED || state == ConnectionState.CONNECTING
            }
            ?: selectedName?.let(repository::selectedProfile)?.name
        tile.label = getString(R.string.app_name)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            tile.subtitle = buildTileSubtitle(state, selectedTitle)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) tile.stateDescription = buildTileSubtitle(state, selectedTitle)
        tile.contentDescription = "${getString(R.string.app_name)}: ${buildTileSubtitle(state, selectedTitle)}"
        tile.icon = Icon.createWithResource(this, R.drawable.ic_tile)
        tile.state = if (QuickTilePolicy.isActive(state)) Tile.STATE_ACTIVE else Tile.STATE_INACTIVE
        tile.updateTile()
    }

    private fun buildTileSubtitle(
        state: ConnectionState,
        selectedName: String?
    ): String = when (state) {
        ConnectionState.CONNECTED -> selectedName ?: getString(R.string.quick_tile_choose_location)
        ConnectionState.CONNECTING -> getString(R.string.vpn_notification_connecting)
        ConnectionState.DISCONNECTING -> getString(R.string.quick_tile_disconnecting)
        ConnectionState.DISCONNECTED -> selectedName ?: getString(R.string.quick_tile_choose_location)
        ConnectionState.ERROR -> getString(R.string.home_connection_error)
    }

    private fun triggerSystemHaptic() {
        val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            getSystemService(VibratorManager::class.java)
                ?.defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            getSystemService(VIBRATOR_SERVICE) as? Vibrator
        } ?: return

        if (!vibrator.hasVibrator()) return

        runCatching {
            when {
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q -> vibrator.vibrate(
                    VibrationEffect.createPredefined(VibrationEffect.EFFECT_CLICK)
                )
                Build.VERSION.SDK_INT >= Build.VERSION_CODES.O -> vibrator.vibrate(
                    VibrationEffect.createOneShot(8L, VibrationEffect.DEFAULT_AMPLITUDE)
                )
                else -> {
                    @Suppress("DEPRECATION")
                    vibrator.vibrate(8L)
                }
            }
        }
    }

    @SuppressLint("StartActivityAndCollapseDeprecated")
    @Suppress("DEPRECATION")
    private fun openApp() {
        val intent = Intent(this, HomeActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        }
        try { if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val pendingIntent = PendingIntent.getActivity(
                this,
                41,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            )
            startActivityAndCollapse(pendingIntent)
        } else {
            startActivityAndCollapse(intent)
        } } catch (_: android.content.ActivityNotFoundException) { renderTile() }
    }

    private companion object {
        val MAIN_HANDLER = Handler(Looper.getMainLooper())
        const val UI_PREFS = "idrug_ui"
        const val KEY_SELECTED_LOCATION = "selected_location"
        const val KEY_LAST_ACCOUNT_ID = "last_account_id"
        const val KEY_LAST_ACCOUNT_SUBSCRIPTION_URL = "last_account_subscription_url"
        const val KEY_LAST_ACCOUNT_SESSION_FINGERPRINT = "last_account_session_fingerprint"
        const val ACTION_TUNNEL_STATE_CHANGED =
            "pw.idrug.connections.action.REFRESH_TUNNEL_STATES"

    }
}
