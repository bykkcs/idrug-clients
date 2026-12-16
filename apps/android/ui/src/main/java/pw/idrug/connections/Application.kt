package pw.idrug.connections

import android.os.Build
import android.os.StrictMode
import java.lang.ref.WeakReference
import java.util.Locale
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import okhttp3.OkHttpClient
import pw.idrug.connections.account.AccountRepository
import pw.idrug.connections.connection.ConnectionController
import pw.idrug.connections.connection.ConnectionProfileStore
import pw.idrug.connections.connection.ConnectionRepository
import pw.idrug.connections.connection.SmartRoutingRepository
import pw.idrug.connections.connection.SubscriptionAutoUpdateScheduler
import pw.idrug.connections.engine.util.DnsCache
import pw.idrug.connections.home.LatencyTestCoordinator
import pw.idrug.connections.notifications.NotificationChannels
import pw.idrug.connections.storage.IDrugPreferences
import pw.idrug.connections.util.runCatchingPreservingCancellation
import pw.idrug.connections.vpn.logging.IDrugDiagnostics
import pw.idrug.connections.vpn.logging.IDrugRuntimeProfiler
import pw.idrug.connections.vpn.logging.DiagnosticEventCode
import pw.idrug.connections.vpn.logging.DiagnosticJournal
import pw.idrug.connections.vpn.logging.DiagnosticSeverity
import pw.idrug.connections.vpn.logging.DiagnosticNetworkListener

class Application : android.app.Application() {
    private val coroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)

    private val httpClient: OkHttpClient by lazy {
        val builder = OkHttpClient.Builder()
            .connectTimeout(12, TimeUnit.SECONDS)
            .readTimeout(20, TimeUnit.SECONDS)
            .writeTimeout(20, TimeUnit.SECONDS)
            .callTimeout(30, TimeUnit.SECONDS)
            .followRedirects(false)
            .followSslRedirects(false)
            .eventListenerFactory(DiagnosticNetworkListener)
        builder.build()
    }

    private lateinit var profileStore: ConnectionProfileStore
    private lateinit var connectionController: ConnectionController
    private lateinit var connectionRepository: ConnectionRepository
    private lateinit var accountRepository: AccountRepository
    private lateinit var latencyTestCoordinator: LatencyTestCoordinator
    private lateinit var connectionHealthMonitor: pw.idrug.connections.connection.ConnectionHealthMonitor

    override fun onCreate() {
        super.onCreate()
        // No account/controller initialization or scheduling in the disposable probe process.
        val processName = if (Build.VERSION.SDK_INT >= 28) getProcessName() else {
            java.io.File("/proc/self/cmdline").readText().trimEnd('\u0000')
        }
        val isProbeProcess = processName.endsWith(":probe")
        if (isProbeProcess) {
            IDrugDiagnostics.initialize(
                this,
                getSharedPreferences(IDrugPreferences.ENGINE, MODE_PRIVATE)
                    .getBoolean(IDrugDiagnostics.PREFERENCE_KEY, false),
                isProbeProcess = true
            )
            return
        }
        DnsCache.initialize(this)
        IDrugPreferences.migrate(this)
        pw.idrug.connections.play.PlayPushNotifications.initialize(this)
        IDrugRuntimeProfiler.initialize(this)
        IDrugDiagnostics.initialize(
            this,
            getSharedPreferences(IDrugPreferences.ENGINE, MODE_PRIVATE)
                .getBoolean(IDrugDiagnostics.PREFERENCE_KEY, false),
            isProbeProcess = false
        )
        DiagnosticJournal.record(DiagnosticEventCode.APP_STARTUP_PREFERENCES, DiagnosticSeverity.INFO)
        DiagnosticJournal.record(DiagnosticEventCode.APP_STARTUP_COMPONENTS, DiagnosticSeverity.INFO)
        profileStore = ConnectionProfileStore(this)
        coroutineScope.launch(Dispatchers.IO) {
            runCatching {
                profileStore.protectLegacyPayloads()
                pw.idrug.connections.storage.EncryptedStringPreferences.accountUi(this@Application).migrateLegacyStrings()
            }
                .onFailure { IDrugDiagnostics.error("Profile storage protection failed", it) }
        }
        connectionController = ConnectionController(this, profileStore)
        connectionRepository = ConnectionRepository(
            this,
            profileStore,
            connectionController,
            SmartRoutingRepository(this, httpClient)
        )
        accountRepository = AccountRepository(this, httpClient)
        latencyTestCoordinator = LatencyTestCoordinator(this)
        connectionHealthMonitor = pw.idrug.connections.connection.ConnectionHealthMonitor(
            this,
            connectionController
        ).also { it.start() }
        NotificationChannels.create(this)
        SubscriptionAutoUpdateScheduler.configure(
            this,
            getSharedPreferences(IDrugPreferences.ENGINE, MODE_PRIVATE).getBoolean(
                SubscriptionAutoUpdateScheduler.PREFERENCE_KEY,
                true
            )
        )
        coroutineScope.launch(Dispatchers.IO) {
            runCatchingPreservingCancellation {
                connectionRepository.refreshSmartRouting(minIntervalMillis = 6 * 3_600_000L)
            }.onFailure {
                DiagnosticJournal.record(DiagnosticEventCode.ROUTING_FAILURE, DiagnosticSeverity.WARNING, it)
            }
        }
        if (BuildConfig.DEBUG) {
            StrictMode.setVmPolicy(StrictMode.VmPolicy.Builder().detectAll().penaltyLog().build())
            StrictMode.setThreadPolicy(
                StrictMode.ThreadPolicy.Builder().detectAll().penaltyLog().build()
            )
        }
        DiagnosticJournal.record(DiagnosticEventCode.APP_STARTUP_READY, DiagnosticSeverity.INFO)
    }

    override fun onTerminate() {
        latencyTestCoordinator.close()
        connectionHealthMonitor.close()
        coroutineScope.cancel()
        super.onTerminate()
    }

    companion object {
        val USER_AGENT: String = String.format(
            Locale.ENGLISH,
            "iDrugConnections/%s (Android %d; %s; %s %s)",
            BuildConfig.VERSION_NAME,
            Build.VERSION.SDK_INT,
            Build.SUPPORTED_ABIS.firstOrNull() ?: "unknown ABI",
            Build.MANUFACTURER,
            Build.MODEL
        )

        private lateinit var weakSelf: WeakReference<Application>

        fun get(): Application = checkNotNull(weakSelf.get())
        fun getCoroutineScope(): CoroutineScope = get().coroutineScope
        fun getHttpClient(): OkHttpClient = get().httpClient
        fun getConnectionProfileStore(): ConnectionProfileStore = get().profileStore
        fun getConnectionController(): ConnectionController = get().connectionController
        fun getConnectionRepository(): ConnectionRepository = get().connectionRepository
        fun getAccountRepository(): AccountRepository = get().accountRepository
        fun getLatencyTestCoordinator(): LatencyTestCoordinator = get().latencyTestCoordinator
        fun requestConnectionHealthCheck() = get().connectionHealthMonitor.requestHealthCheck()
    }

    init {
        weakSelf = WeakReference(this)
    }
}
