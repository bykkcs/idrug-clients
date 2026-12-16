package dev.cluvex.zedsecure.desktop

import dev.cluvex.zedsecure.core.CoreProbe
import dev.cluvex.zedsecure.core.LogBus
import dev.cluvex.zedsecure.core.VpnManager
import dev.cluvex.zedsecure.data.config.ConfigRepository
import dev.cluvex.zedsecure.desktop.platform.DesktopProbe
import dev.cluvex.zedsecure.desktop.platform.DesktopVpn
import dev.cluvex.zedsecure.domain.model.AppSettings
import dev.cluvex.zedsecure.domain.model.ConnectionState
import dev.cluvex.zedsecure.domain.model.RunMode
import dev.cluvex.zedsecure.platform.KeyValueStore
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import kotlinx.serialization.json.*

internal fun runIdrugBackend() {
    val settings = AppSettings(runMode = RunMode.Vpn)
    DesktopVpn.settingsProvider = { settings }
    CoreProbe.measureDelay = DesktopProbe::measureDelay
    CoreProbe.measureOutboundDelay = DesktopProbe::measureOutboundDelay
    try {
        generateSequence(::readlnOrNull).forEach { line ->
            val response = runCatching {
                val request = Json.parseToJsonElement(line).jsonObject
                when (request.getValue("command").jsonPrimitive.content) {
                    "connect", "validate" -> {
                        val validateOnly = request.getValue("command").jsonPrimitive.content == "validate"
                        val started = System.nanoTime()
                        if (!validateOnly) stopIdrugConnection()
                        val stopped = System.nanoTime()
                        val repository = ConfigRepository(SessionStore())
                        val profile = request.getValue("profile").jsonPrimitive.content
                        if (profile.startsWith("{") && ("geoip:" in profile || "geosite:" in profile)) {
                            installBundledGeoAssets()
                        }
                        if (request["xray"]?.jsonPrimitive?.booleanOrNull == true) {
                            repository.addRawJson(profile).getOrThrow()
                        } else {
                            repository.importText(profile).getOrThrow()
                        }
                        require(repository.activeProfile() != null)
                        if (validateOnly) return@runCatching buildJsonObject { put("state", "Validated") }
                        DesktopVpn.ruleOutboundsProvider = { repository.resolveRuleOutbounds(it) }
                        DesktopVpn.ruleGroupsProvider = {
                            repository.resolveRuleGroups(it, settings.autoSelectExcludedCountries.toSet())
                        }
                        DesktopVpn.chainConfigProvider = { profile, options ->
                            runCatching { repository.buildChainConfig(profile, options) }.getOrNull()
                        }
                        val imported = System.nanoTime()
                        val connectionStartedAt = System.currentTimeMillis()
                        DesktopVpn.toggle(repository)
                        runBlocking {
                            withTimeout(120_000) {
                                VpnManager.status.first {
                                    it.state == ConnectionState.Connected || it.state == ConnectionState.Error
                                }
                            }
                        }
                        val finished = System.nanoTime()
                        runCatching {
                            val dir = java.io.File(System.getenv("APPDATA"), "idrug-connections-rust")
                            dir.mkdirs()
                            val file = java.io.File(dir, "zedsecure-timing.log")
                            if (file.length() > 262144) file.writeText("")
                            val mode = when {
                                LogBus.entries.value.any {
                                    it.time >= connectionStartedAt &&
                                        it.text.contains("TUN unavailable — falling back to system proxy")
                                } -> "proxyFallback"
                                else -> "unconfirmed"
                            }
                            file.appendText("${System.currentTimeMillis()} stopMs=${(stopped-started)/1000000} importMs=${(imported-stopped)/1000000} startMs=${(finished-imported)/1000000} state=${VpnManager.status.value.state.name} mode=$mode\n")
                        }
                        statusReply()
                    }
                    "disconnect" -> {
                        stopIdrugConnection()
                        statusReply()
                    }
                    "status" -> statusReply()
                    "probe" -> buildJsonObject {
                        put("delayMs", DesktopProbe.measureDelay(request.getValue("url").jsonPrimitive.content))
                    }
                    else -> error("Unknown command")
                }
            }.getOrElse {
                buildJsonObject { put("state", "Error") }
            }
            println("IDRUG_BACKEND " + response)
        }
    } finally {
        DesktopVpn.shutdown()
    }
}

private fun statusReply() = buildJsonObject {
    put("state", VpnManager.status.value.state.name)
}

private fun stopIdrugConnection() {
    if (VpnManager.status.value.state == ConnectionState.Idle) return
    DesktopVpn.stop()
    runBlocking {
        withTimeout(90_000) {
            VpnManager.status.first { it.state == ConnectionState.Idle }
        }
    }
}

private class SessionStore : KeyValueStore {
    private val values = java.util.concurrent.ConcurrentHashMap<String, String>()
    override fun getString(key: String): String? = values[key]
    override fun putString(key: String, value: String?) {
        if (value == null) values.remove(key) else values[key] = value
    }
    override fun getInt(key: String, default: Int) = getString(key)?.toIntOrNull() ?: default
    override fun putInt(key: String, value: Int) = putString(key, value.toString())
    override fun getBoolean(key: String, default: Boolean) = getString(key)?.toBooleanStrictOrNull() ?: default
    override fun putBoolean(key: String, value: Boolean) = putString(key, value.toString())
    override fun remove(key: String) {
        values.remove(key)
    }
}

// jpackage entry point when using the upstream Windows release image.
@JvmName("main")
fun launchIdrugDesktop(args: Array<String>) {
    if (args.firstOrNull() == "--idrug-backend") {
        runIdrugBackend()
    } else {
        main(args)
    }
}

private fun installBundledGeoAssets() {
    val cores = java.io.File(System.getProperty("jpackage.app-path")).parentFile.parentFile
    val assets = dev.cluvex.zedsecure.desktop.core.DesktopGeoAssets.dir
    for (name in listOf("geoip.dat", "geosite.dat")) {
        val target = assets.resolve(name)
        if (target.length() > 0) continue
        val temp = java.io.File.createTempFile("idrug-geo-", ".part", assets)
        try {
            cores.resolve(name).copyTo(temp, overwrite = true)
            if (target.length() == 0L) {
                java.nio.file.Files.move(temp.toPath(), target.toPath(), java.nio.file.StandardCopyOption.ATOMIC_MOVE)
            }
        } finally {
            temp.delete()
        }
    }
}
