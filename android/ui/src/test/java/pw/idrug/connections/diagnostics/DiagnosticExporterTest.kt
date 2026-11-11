package pw.idrug.connections.diagnostics

import pw.idrug.connections.vpn.logging.IDrugLogger
import pw.idrug.connections.vpn.logging.DiagnosticEventCode
import pw.idrug.connections.vpn.logging.DiagnosticProcess
import pw.idrug.connections.vpn.logging.DiagnosticSeverity
import pw.idrug.connections.vpn.logging.SafeDiagnosticEvent
import pw.idrug.connections.engine.util.LogBuffer
import pw.idrug.connections.vpn.logging.RuntimeCounters
import pw.idrug.connections.vpn.logging.RuntimeNetworkSnapshot
import pw.idrug.connections.vpn.logging.RuntimeProfileSample
import pw.idrug.connections.vpn.logging.RuntimeProfileSnapshot
import java.io.File
import java.util.zip.ZipFile
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class DiagnosticExporterTest {
    @Test
    fun `DNS success and failure remain distinguishable without exposing addresses`() {
        val success = DiagnosticExporter.redactMessage("network DNS result ipv4=2 ipv6=0 failed=false")
        val failure = DiagnosticExporter.redactMessage("network DNS result ipv4=0 ipv6=0 failed=true")
        assertTrue(success, success.contains("failed=false"))
        assertTrue(success, success.contains("ipv4=2"))
        assertTrue(failure, failure.contains("failed=true"))
        assertFalse(failure.contains("failed=false"))
    }

    @get:Rule
    val temporaryFolder = TemporaryFolder()

    @Test
    fun `structured events become readable lines without leaking extra fields`() {
        val event = SafeDiagnosticEvent(
            1L, 2L, DiagnosticProcess.MAIN, DiagnosticSeverity.ERROR,
            DiagnosticEventCode.VPN_FAILURE
        ).jsonLine().toByteArray()
        val injected = """{"time_ms":2,"process":"main","severity":"error","code":"dns_failure","failure":"dns","token":"secret.example.com"}""" + "\n"
        val archive = DiagnosticExporter.writeArchive(
            directory = temporaryFolder.newFolder("structured"),
            metadata = metadata(),
            entries = emptyList(),
            nowMillis = 1_750_000_000_000L,
            journalBytes = event + injected.toByteArray()
        )
        ZipFile(archive).use { zip ->
            assertNull(zip.getEntry("events.jsonl"))
            val logs = zip.getInputStream(zip.getEntry("logs.txt")).bufferedReader().readText()
            assertTrue(logs.contains("event=VPN_FAILURE"))
            assertTrue(logs.contains("event=DNS_FAILURE failure=DNS"))
            assertFalse(logs.contains("secret.example.com"))
        }
    }

    @Test
    fun `redaction drops credentials endpoints identities and arbitrary text`() {
        val secretUuid = "550e8400-e29b-41d4-a716-446655440000"
        val message = """
            startVpn begin name=My-Smart-Profile endpoint=150.241.98.123:443
            host=private-gateway.example.com sni=cdn.secret.example token=eyJhbGciOiJIUzI1NiJ9.very-secret
            subscription=vless://$secretUuid@private-gateway.example.com:443?security=reality
            accountId=938475938475 packets=42 error=SocketTimeoutException:private-gateway.example.com
        """.trimIndent()

        val redacted = DiagnosticExporter.redactMessage(message)

        assertTrue(redacted.contains("startvpn"))
        assertTrue(redacted.contains("packets=42"))
        assertTrue(redacted, redacted.contains("exception=SocketTimeoutException"))
        assertFalse(redacted.contains("My-Smart-Profile", ignoreCase = true))
        assertFalse(redacted.contains("150.241.98.123"))
        assertFalse(redacted.contains("private-gateway", ignoreCase = true))
        assertFalse(redacted.contains("secret.example", ignoreCase = true))
        assertFalse(redacted.contains(secretUuid, ignoreCase = true))
        assertFalse(redacted.contains("938475938475"))
        assertFalse(redacted.contains("eyJhbGci", ignoreCase = true))
        assertFalse(redacted.contains("vless://", ignoreCase = true))
    }

    @Test
    fun `unknown free form log is replaced rather than copied`() {
        val redacted = DiagnosticExporter.redactMessage(
            "SuperPrivateSingleLabelHost myPersonalConfigName 998877665544332211"
        )

        assertEquals("redacted", redacted)
    }

    @Test
    fun `quoted and single label network values cannot pass through the allowlist`() {
        val redacted = DiagnosticExporter.redactMessage(
            """{"sni":"connected","host":"start","accountId":"123456789"} """ +
                "server privatebox network 2001:db8::1 UnknownPrivateException retry"
        )

        assertEquals("retry", redacted)
        assertFalse(redacted.contains("connected"))
        assertFalse(redacted.contains("start"))
        assertFalse(redacted.contains("privatebox"))
        assertFalse(redacted.contains("123456789"))
        assertFalse(redacted.contains("2001:db8", ignoreCase = true))
        assertFalse(redacted.contains("UnknownPrivateException"))
    }

    @Test
    fun `archive is bounded and only contains fixed safe entries`() {
        val now = 1_750_000_000_000L
        val secret = "should-never-be-exported.example.com"
        val entries = List(2_000) { index ->
            LogBuffer.Entry(
                timestamp = now - index,
                level = IDrugLogger.Level.error,
                message = "lwip TUN write error endpoint=$secret token=secret-$index packets=$index"
            )
        }

        val archive = DiagnosticExporter.writeArchive(
            directory = temporaryFolder.newFolder("diagnostics"),
            metadata = metadata(
                versionName = "2.0.1\nhost=$secret",
                manufacturer = "Google\nserver=$secret",
                model = "Pixel 9\tsni=$secret"
            ),
            entries = entries,
            nowMillis = now
        )

        assertTrue(archive.length() in 1..DiagnosticExporter.MAX_ARCHIVE_BYTES)
        ZipFile(archive).use { zip ->
            val names = zip.entries().asSequence().map { it.name }.toList()
            assertEquals(listOf("report.json", "runtime_profile.json", "logs.txt"), names)

            val report = zip.getInputStream(zip.getEntry("report.json")).bufferedReader().readText()
            val profile = zip.getInputStream(zip.getEntry("runtime_profile.json")).bufferedReader().readText()
            val logs = zip.getInputStream(zip.getEntry("logs.txt")).bufferedReader().readText()
            assertFalse(report.contains(secret, ignoreCase = true))
            assertFalse(profile.contains(secret, ignoreCase = true))
            assertTrue(profile.contains("\"schema_version\":1"))
            assertFalse(logs.contains(secret, ignoreCase = true))
            assertFalse(logs.contains("token=secret", ignoreCase = true))
            assertTrue(logs.toByteArray().size <= DiagnosticExporter.MAX_LOG_BYTES)
            assertTrue(logs.lineSequence().filter(String::isNotBlank).count() <= DiagnosticExporter.MAX_LOG_ENTRIES)
            assertTrue(logs.contains("lwip"))
            assertTrue(logs.contains("packets="))
        }
    }

    @Test
    fun `runtime profile exports bounded deltas and no free form identity`() {
        val firstCounters = RuntimeCounters(tunPacketsUp = 10, tunBytesUp = 500, tcpOpened = 2)
        val secondCounters = firstCounters.copy(
            tunPacketsUp = 17,
            tunBytesUp = 1_200,
            tcpOpened = 5,
            realityAttempts = 3,
            realitySuccesses = 3,
            realityActive = 2,
            realityPeak = 3,
            muxSessionsOpened = 5,
            muxSessionsReused = 4,
            muxSessionActive = 2,
            muxPhysicalOpened = 1,
            muxPhysicalActive = 1,
            networkCallbacksActive = 1,
            readersActive = 1
        )
        fun sample(at: Long, cpu: Long, counters: RuntimeCounters) = RuntimeProfileSample(
            elapsedRealtimeMs = at,
            processCpuTimeMs = cpu,
            heapUsedBytes = 20_000_000,
            nativeHeapBytes = 2_000_000,
            threadCount = 12,
            gcCount = 4,
            gcTimeMs = 9,
            blockingGcCount = 1,
            uidRxBytes = 1_000,
            uidTxBytes = 500,
            batteryCurrentUa = -210_000,
            batteryChargeCounterUah = 3_100_000,
            batteryVoltageMv = 4_000,
            batteryPercent = 70,
            batteryTemperatureDeciC = 350,
            batteryCharging = false,
            powerSave = false,
            deviceIdle = false,
            interactive = false,
            thermalStatus = 0,
            network = RuntimeNetworkSnapshot(cellular = true, validated = true, metered = true),
            vpnConnected = true,
            vpnUptimeMs = at,
            counters = counters
        )
        val bytes = DiagnosticExporter.runtimeProfileJson(
            RuntimeProfileSnapshot(
                enabled = true,
                capturedAtElapsedMs = 12_500,
                counters = secondCounters,
                samples = listOf(sample(10_000, 100, firstCounters), sample(11_000, 125, secondCounters))
            )
        )
        val json = bytes.toString(Charsets.UTF_8)

        assertTrue(bytes.size < 8 * 1024 * 1024)
        assertTrue(json.contains("\"process_cpu_delta_ms\":25"))
        assertTrue(json.contains("\"tun_packets_up\":7"))
        assertTrue(json.contains("\"reality_successes\":3"))
        assertTrue(json.contains("\"mux_sessions_reused\":4"))
        assertTrue(json.contains("\"mux_physical_opened\":1"))
        assertTrue(json.contains("\"readers_active\":1"))
        assertFalse(json.contains("host", ignoreCase = true))
        assertFalse(json.contains("package", ignoreCase = true))
    }

    @Test
    fun `archive streaming preserves the standalone runtime profile format`() {
        val counters = RuntimeCounters(tcpOpened = 3, realityAttempts = 3)
        val sample = RuntimeProfileSample(
            elapsedRealtimeMs = 1_000,
            processCpuTimeMs = 25,
            heapUsedBytes = 20_000_000,
            nativeHeapBytes = 2_000_000,
            threadCount = 12,
            gcCount = 1,
            gcTimeMs = 2,
            blockingGcCount = 0,
            uidRxBytes = 1_000,
            uidTxBytes = 500,
            batteryCurrentUa = null,
            batteryChargeCounterUah = null,
            batteryVoltageMv = null,
            batteryPercent = null,
            batteryTemperatureDeciC = null,
            batteryCharging = null,
            powerSave = false,
            deviceIdle = false,
            interactive = false,
            thermalStatus = null,
            network = RuntimeNetworkSnapshot(cellular = true, validated = true),
            vpnConnected = true,
            vpnUptimeMs = 1_000,
            counters = counters
        )
        val profile = RuntimeProfileSnapshot(
            enabled = true,
            capturedAtElapsedMs = 1_500,
            counters = counters,
            samples = listOf(sample)
        )
        val expected = DiagnosticExporter.runtimeProfileJson(profile)

        val archive = DiagnosticExporter.writeArchive(
            directory = temporaryFolder.newFolder("streaming-profile"),
            metadata = metadata(),
            entries = emptyList(),
            nowMillis = 1_750_000_000_000L,
            runtimeProfile = profile
        )

        ZipFile(archive).use { zip ->
            val actual = zip.getInputStream(zip.getEntry("runtime_profile.json")).readBytes()
            assertArrayEquals(expected, actual)
        }
    }

    @Test
    fun `full one hour profile fits the diagnostics archive`() {
        val counters = RuntimeCounters(tcpActive = 4, udpActive = 8, realityActive = 4)
        val template = RuntimeProfileSample(
            elapsedRealtimeMs = 0,
            processCpuTimeMs = 0,
            heapUsedBytes = 42_000_000,
            nativeHeapBytes = 8_000_000,
            threadCount = 24,
            gcCount = 4,
            gcTimeMs = 12,
            blockingGcCount = 1,
            uidRxBytes = 1_000,
            uidTxBytes = 500,
            batteryCurrentUa = -180_000,
            batteryChargeCounterUah = 3_000_000,
            batteryVoltageMv = 3_900,
            batteryPercent = 60,
            batteryTemperatureDeciC = 360,
            batteryCharging = false,
            powerSave = false,
            deviceIdle = true,
            interactive = false,
            thermalStatus = 0,
            network = RuntimeNetworkSnapshot(cellular = true, validated = true, metered = true),
            vpnConnected = true,
            vpnUptimeMs = 0,
            counters = counters
        )
        val samples = List(3_600) { index ->
            val elapsed = index * 1_000L
            template.copy(
                elapsedRealtimeMs = elapsed,
                processCpuTimeMs = index.toLong(),
                uidRxBytes = 1_000L + index,
                uidTxBytes = 500L + index,
                vpnUptimeMs = elapsed
            )
        }
        val profile = RuntimeProfileSnapshot(
            enabled = true,
            capturedAtElapsedMs = 3_600_000L,
            counters = counters,
            samples = samples
        )

        val archive = DiagnosticExporter.writeArchive(
            directory = temporaryFolder.newFolder("one-hour-profile"),
            metadata = metadata(),
            entries = emptyList(),
            nowMillis = 1_750_000_000_000L,
            runtimeProfile = profile
        )

        assertTrue(archive.length() in 1..DiagnosticExporter.MAX_ARCHIVE_BYTES)
        ZipFile(archive).use { zip ->
            val json = zip.getInputStream(zip.getEntry("runtime_profile.json"))
                .bufferedReader().readText()
            assertTrue(json.contains("\"window_seconds\":3599.0"))
            assertTrue(json.contains("\"adaptive_sampling\":true"))
            assertTrue(json.contains("\"native_activity_available\":false"))
            assertTrue(json.contains("\"sample_count\":3600"))
        }
    }

    @Test
    fun `old diagnostics are pruned without touching unrelated cache files`() {
        val directory = temporaryFolder.newFolder("pruning")
        val unrelated = File(directory, "user-file.zip").apply { writeText("keep") }
        repeat(7) { index ->
            File(directory, "idrug-diagnostics-${100 + index}.zip").apply {
                writeText("old")
                setLastModified((index + 1).toLong())
            }
        }
        File(directory, "idrug-diagnostics-interrupted.zip.tmp").writeText("partial")

        val archive = DiagnosticExporter.writeArchive(
            directory = directory,
            metadata = metadata(),
            entries = emptyList(),
            nowMillis = 1_750_000_000_000L
        )

        val diagnostics = directory.listFiles().orEmpty().filter {
            it.name.startsWith("idrug-diagnostics-") && it.name.endsWith(".zip")
        }
        assertEquals(DiagnosticExporter.MAX_ARCHIVE_FILES, diagnostics.size)
        assertTrue(archive in diagnostics)
        assertTrue(unrelated.exists())
        assertFalse(directory.resolve("idrug-diagnostics-interrupted.zip.tmp").exists())
    }

    private fun metadata(
        versionName: String = "2.0.1",
        manufacturer: String = "Google",
        model: String = "Pixel 9"
    ) = DiagnosticExporter.SafeMetadata(
        createdAtEpochMs = 1_750_000_000_000L,
        versionName = versionName,
        versionCode = 16,
        debugBuild = false,
        manufacturer = manufacturer,
        model = model,
        sdk = 36,
        abi = "arm64-v8a",
        processUptimeMs = 30_000L,
        heapUsedBytes = 12_000_000L,
        heapMaxBytes = 256_000_000L,
        availableProcessors = 8,
        powerSaveMode = false,
        deviceIdleMode = false,
        interactive = true,
        thermalStatus = 2,
        batteryPercent = 80,
        batteryTemperatureDeciC = 365,
        batteryCharging = false,
        networkMetered = true,
        hasWifi = false,
        hasCellular = true,
        hasEthernet = false,
        hasVpnTransport = true,
        networkValidated = true,
        vpnState = "CONNECTED",
        downloadedBytes = 1_024L,
        uploadedBytes = 512L
    )

    @Test
    fun `vpn failure category is useful without exporting raw error text`() {
        assertEquals("underlying_network", DiagnosticExporter.classifyVpnFailure("Android could not select a usable physical network"))
        assertEquals("tun_establish", DiagnosticExporter.classifyVpnFailure("Android could not establish the VPN interface"))
        assertEquals("packet_frontend", DiagnosticExporter.classifyVpnFailure("HEV packet tunnel initialization failed"))
        assertEquals("xray_start", DiagnosticExporter.classifyVpnFailure("libXray runXray failed"))
        assertEquals("other", DiagnosticExporter.classifyVpnFailure("something unexpected"))
        assertNull(DiagnosticExporter.classifyVpnFailure(null))
    }
}
