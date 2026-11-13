package pw.idrug.connections.vpn

import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import org.junit.runner.RunWith
import pw.idrug.connections.Application
import pw.idrug.connections.connection.AppRoutingMode
import pw.idrug.connections.connection.AppRoutingSettings
import pw.idrug.connections.connection.ConnectionState
import pw.idrug.connections.vpn.logging.IDrugDiagnostics
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** Exercises the production service with profiles already stored on the device. */
@RunWith(AndroidJUnit4::class)
class ServerSwitchSmokeTest {
    @Test
    fun repeatedlySwitchesStoredProfilesWithoutRestartingTun() {
        val instrumentation = InstrumentationRegistry.getInstrumentation()
        val targetContext = instrumentation.targetContext
        val repository = Application.getConnectionRepository()
        val profiles = repository.profileNames()
            .flatMap { name -> repository.profiles(name).map { name to it } }
            .distinctBy { (_, config) -> config.id }

        assertTrue("At least two stored profiles are required", profiles.size >= 2)
        IDrugDiagnostics.setEnabled(true)
        val probeRouting = AppRoutingSettings(
            mode = AppRoutingMode.ONLY_SELECTED,
            selectedApplications = listOf(
                targetContext.packageName,
                instrumentation.context.packageName
            ).distinct()
        )

        val sequence = buildList {
            add(profiles[0])
            add(profiles[1])
            if (profiles.size > 2) add(profiles[2]) else add(profiles[0])
            add(profiles[0])
            add(profiles[1])
        }
        sequence.forEachIndexed { step, (name, config) ->
            val state = repository.controller.connect(name, config, probeRouting)
            assertEquals("Failed to connect ${config.name}", ConnectionState.CONNECTED, state)
            val stage = "switch $step to ${config.name}"
            val vpn = VpnDataplaneProbe.requireVpnNetwork(targetContext, 3_000, stage)
            VpnDataplaneProbe.assertFirstDnsAndHttps(
                targetContext,
                vpn,
                System.nanoTime(),
                stage
            )
            instrumentation.waitForIdleSync()
            assertEquals("Connection dropped after ${config.name}", ConnectionState.CONNECTED, repository.controller.state())
            assertEquals(config.id, repository.controller.activeConfigurationId)
        }

        // UI and QuickTileService share ConnectionController.state(). A native tunnel in
        // STOPPING must stay transitional; publishing DISCONNECTED early enables a second
        // START while the old lwIP generation still owns global state.
        val stopExecutor = Executors.newSingleThreadExecutor()
        val stopResult = stopExecutor.submit<ConnectionState> {
            repository.controller.disconnect()
        }
        try {
            val stopDeadline = android.os.SystemClock.elapsedRealtime() + 12_000L
            while (!stopResult.isDone &&
                android.os.SystemClock.elapsedRealtime() < stopDeadline
            ) {
                when (repository.controller.state()) {
                    ConnectionState.DISCONNECTING -> Unit
                    ConnectionState.DISCONNECTED -> fail(
                        "tile/UI published DISCONNECTED before STOP completed"
                    )
                    ConnectionState.ERROR -> fail("VPN entered ERROR while stopping")
                    else -> Unit
                }
                Thread.sleep(5L)
            }
            assertEquals(
                ConnectionState.DISCONNECTED,
                stopResult.get(1L, TimeUnit.SECONDS)
            )
        } finally {
            stopExecutor.shutdownNow()
        }
        assertEquals(ConnectionState.DISCONNECTED, repository.controller.state())
        VpnDataplaneProbe.awaitVpnGone(targetContext, 3_000L, "final stop")
    }
}
