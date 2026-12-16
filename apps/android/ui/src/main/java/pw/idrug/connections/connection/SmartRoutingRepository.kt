package pw.idrug.connections.connection

import android.annotation.SuppressLint
import android.content.Context
import android.util.AtomicFile
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.rules.ServiceCatalog
import java.security.MessageDigest
import java.util.Locale
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import okhttp3.OkHttpClient
import okhttp3.Request
import org.json.JSONArray
import org.json.JSONObject
import pw.idrug.connections.Application
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.network.readBytesLimited
import pw.idrug.connections.storage.IDrugPreferences

/** Runtime routing is driven only by persisted capability metadata. */
fun ProxyConfiguration.usesServerManagedRouting(): Boolean = serverManagedRouting == true

/**
 * Converts legacy label-based profiles at the storage/import boundary. The
 * result is explicit, so subsequent renames cannot change routing behaviour.
 */
internal fun normalizeRoutingMetadata(
    profiles: List<ProxyConfiguration>,
    previousProfiles: List<ProxyConfiguration> = emptyList()
): List<ProxyConfiguration> {
    val unmatchedPrevious = previousProfiles.toMutableList()
    return profiles.map { profile ->
        val previousIndex = unmatchedPrevious.indexOfFirst { it.id == profile.id }
            .takeIf { it >= 0 }
            ?: unmatchedPrevious.indexOfFirst(profile::contentEquals).takeIf { it >= 0 }
            ?: unmatchedPrevious.indexOfFirst(profile::sameSubscriptionEndpoint).takeIf { it >= 0 }
        val previous = previousIndex?.let(unmatchedPrevious::removeAt)
        val managed = profile.serverManagedRouting
            ?: previous?.serverManagedRouting
            ?: legacyServerManagedRoutingLabel(profile.name)
        val routingLocationKey = when {
            managed -> profile.routingLocationKey ?: previous?.routingLocationKey ?: "smart"
            profile.serverManagedRouting == false && previous?.serverManagedRouting == true ->
                profile.routingLocationKey
            else -> profile.routingLocationKey ?: previous?.routingLocationKey
        }
        profile.copy(
            id = previous?.id ?: profile.id,
            routingLocationKey = routingLocationKey,
            serverManagedRouting = managed,
            // Explicit presentation metadata survives local edits/legacy URI refreshes.
            // Full JSON carries its own current metadata, so removing it restores label fallback.
            locationKind = profile.locationKind ?: previous?.locationKind.takeIf { profile.fullProfile == null }
        )
    }
}

/**
 * Subscription refreshes create new local IDs and may legitimately change one
 * connection option (for example a corrected TLS fingerprint). Keep the UI
 * identity and selected variant when the actual subscription endpoint is the
 * same, while still distinguishing TCP/XHTTP and different protocol entries.
 */
private fun ProxyConfiguration.sameSubscriptionEndpoint(other: ProxyConfiguration): Boolean =
    outboundProtocol == other.outboundProtocol &&
        serverAddress.equals(other.serverAddress, ignoreCase = true) &&
        serverPort == other.serverPort &&
        transport == other.transport

private fun legacyServerManagedRoutingLabel(name: String): Boolean {
    val label = name.substringBefore("|").trim()
    if ("🔀" in label || "🧠" in label) return true
    val words = label.lowercase(Locale.ROOT)
        .split(NON_WORD_CHARACTERS)
        .filter(String::isNotBlank)
    return words.any { word ->
        word == "smart" || word == "смарт" || word.startsWith("умн")
    }
}

private val NON_WORD_CHARACTERS = Regex("[^\\p{L}\\p{N}]+")

class SmartRoutingRepository(
    context: Context,
    private val httpClient: OkHttpClient
) {
    private val context = context.applicationContext
    private val routingFile = AtomicFile(this.context.filesDir.resolve(ROUTING_FILE))
    private val preferences = this.context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE)
    private val serviceCatalog by lazy { ServiceCatalog.get(this.context) }
    private val syncMutex = Mutex()
    private val json = Json { ignoreUnknownKeys = true }
    private val _userTrafficRules = MutableStateFlow(loadUserTrafficRules())
    val userTrafficRules: StateFlow<List<UserTrafficRule>> = _userTrafficRules.asStateFlow()

    suspend fun syncIfChanged(minIntervalMillis: Long = 0L): Boolean = withContext(Dispatchers.IO) {
        syncMutex.withLock {
            val current = hasCurrentCompiledFile()
            if (minIntervalMillis > 0L) {
                val lastCheck = preferences.getLong("last_checked_at_ms", 0L)
                if (canReuseSmartRouting(current, lastCheck, System.currentTimeMillis(), minIntervalMillis)) {
                    return@withLock false
                }
            }
            syncLocked(current)
        }
    }

    /**
     * Guarantees that rule mode never starts without a usable local descriptor.
     * Existing bundles are upgraded locally; the network is only required on a clean install.
     */
    suspend fun prepareForConnection(allowNetwork: Boolean = true): Boolean = withContext(Dispatchers.IO) {
        if (hasCurrentCompiledFile()) return@withContext false
        syncMutex.withLock {
            if (hasCurrentCompiledFile()) return@withLock false

            if (hasUsableFile()) {
                runCatching {
                    writeCompiled(routingFile.readFully())
                    markCompilerCurrent()
                    notifyRoutingChanged()
                }.onSuccess { return@withLock true }
            }

            runCatching { if (allowNetwork) syncLocked() else installBundledFallback() }.getOrElse {
                runCatching { installBundledFallback() }.getOrDefault(false)
            }
        }
    }

    private fun installBundledFallback(): Boolean {
        writeAtomically(buildBundledFallback())
        markCompilerCurrent()
        notifyRoutingChanged()
        return true
    }

    suspend fun upsertUserTrafficRule(rule: UserTrafficRule) = withContext(Dispatchers.IO) {
        syncMutex.withLock {
            val validated = UserTrafficRuleValidator.validate(rule)
            val current = _userTrafficRules.value
            val duplicate = current.any {
                it.id != validated.id &&
                    it.type == validated.type &&
                    it.value == validated.value
            }
            require(!duplicate) { "Такое условие уже существует" }
            val index = current.indexOfFirst { it.id == validated.id }
            val updated = if (index >= 0) {
                current.toMutableList().apply { this[index] = validated }
            } else {
                require(current.size < MAX_USER_RULES) { "Достигнут лимит пользовательских правил" }
                current + validated
            }
            persistAndCompileUserRules(updated)
        }
    }

    suspend fun setUserTrafficRuleEnabled(id: String, enabled: Boolean) =
        withContext(Dispatchers.IO) {
            syncMutex.withLock {
                val updated = _userTrafficRules.value.map {
                    if (it.id == id) it.copy(enabled = enabled) else it
                }
                if (updated != _userTrafficRules.value) persistAndCompileUserRules(updated)
            }
        }

    suspend fun deleteUserTrafficRule(id: String) = withContext(Dispatchers.IO) {
        syncMutex.withLock {
            val updated = _userTrafficRules.value.filterNot { it.id == id }
            if (updated != _userTrafficRules.value) persistAndCompileUserRules(updated)
        }
    }

    suspend fun moveUserTrafficRule(id: String, offset: Int) = withContext(Dispatchers.IO) {
        syncMutex.withLock {
            val updated = reorderUserTrafficRules(_userTrafficRules.value, id, offset)
            if (updated != _userTrafficRules.value) persistAndCompileUserRules(updated)
        }
    }

    suspend fun replaceUserTrafficRules(rules: List<UserTrafficRule>) =
        withContext(Dispatchers.IO) {
            syncMutex.withLock {
                require(rules.size <= MAX_USER_RULES) {
                    "Достигнут лимит пользовательских правил"
                }
                val validated = rules.map(UserTrafficRuleValidator::validate)
                val duplicate = validated.groupBy { it.type to it.value }
                    .entries
                    .firstOrNull { it.value.size > 1 }
                require(duplicate == null) {
                    "Условие ${duplicate?.key?.second.orEmpty()} повторяется"
                }
                if (validated != _userTrafficRules.value) {
                    persistAndCompileUserRules(validated)
                }
            }
        }

    suspend fun updateSystemTrafficRule(rule: SystemTrafficRule, enabled: Boolean) =
        withContext(Dispatchers.IO) {
            syncMutex.withLock {
                val enginePreferences = context.getSharedPreferences(
                    ENGINE_PREFERENCES,
                    Context.MODE_PRIVATE
                )
                val editor = enginePreferences.edit()
                    .putBoolean(rule.preferenceKey, enabled)
                // XUDP is transported by Mux and cannot operate independently.
                // Reset it on either Mux transition so enabling Mux never also
                // revives a stale, previously hidden XUDP preference.
                if (rule == SystemTrafficRule.MUX) {
                    editor.putBoolean(SystemTrafficRule.XUDP.preferenceKey, false)
                }
                check(editor.commit()) { "Не удалось сохранить системное правило" }

                if (rule == SystemTrafficRule.BLOCK_ADS) {
                    recompileLocalRules()
                }
            }
        }

    private fun syncLocked(targetExists: Boolean = hasCurrentCompiledFile()): Boolean {
        val request = Request.Builder()
            .url("${BuildConfig.API_BASE_URL}/api/v1/routing/rules")
            .header("User-Agent", Application.USER_AGENT)
            .apply {
                if (targetExists) {
                    preferences.getString(KEY_ETAG, null)?.let { header("If-None-Match", it) }
                }
            }
            .build()

        return httpClient.newCall(request).execute().use { response ->
            if (response.code == 304 && targetExists) {
                preferences.edit().putLong("last_checked_at_ms", System.currentTimeMillis()).apply()
                return false
            }
            check(response.isSuccessful) { "Сервер правил ответил с ошибкой ${response.code}" }
            val bytes = response.body.readBytesLimited(MAX_BUNDLE_BYTES)
            require(bytes.isNotEmpty() && bytes.size <= MAX_BUNDLE_BYTES) {
                "Некорректный размер пакета правил"
            }
            val expectedDigest = response.header("X-iDrug-Routing-SHA256")
                ?.lowercase()
                ?.takeIf { it.matches(SHA256_PATTERN) }
                ?: error("Сервер не вернул контрольную сумму правил")
            val actualDigest = MessageDigest.getInstance("SHA-256")
                .digest(bytes)
                .joinToString("") { "%02x".format(it.toInt() and 0xff) }
            require(actualDigest == expectedDigest) { "Контрольная сумма правил не совпала" }
            // A production bundle can contain hundreds of thousands of values.
            // Keep one parsed tree for validation and compilation instead of
            // doubling parse CPU and peak heap for the same 12 MiB payload.
            val root = JSONObject(String(bytes, Charsets.UTF_8))
            validateRemote(root)
            writeCompiled(root)
            preferences.edit()
                .putString(KEY_ETAG, response.header("ETag") ?: "\"$actualDigest\"")
                .putString(KEY_SHA256, actualDigest)
                .putString(KEY_COMPILER_IDENTITY, compilerIdentity())
                .putLong("last_checked_at_ms", System.currentTimeMillis())
                .remove(LEGACY_KEY_COMPILER_VERSION)
                .apply()
            notifyRoutingChanged()
            true
        }
    }

    private fun validateRemote(root: JSONObject) {
        require(root.optInt("schemaVersion") == 1) { "Неподдерживаемая версия правил" }
        require(root.optString("version").isNotBlank()) { "У пакета правил нет версии" }
        require(root.optString("defaultAction") == "direct") { "Некорректное действие по умолчанию" }
        val rules = root.optJSONObject("proxyCurrent") ?: error("В пакете нет правил VPN")
        val domainCount = rules.optJSONArray("domainSuffixes")?.length() ?: 0
        val ipv4Count = rules.optJSONArray("ipv4Cidrs")?.length() ?: 0
        require(domainCount in MIN_DOMAIN_RULES..MAX_DOMAIN_RULES) { "Некорректный список доменов" }
        require(ipv4Count in MIN_IP_RULES..MAX_IP_RULES) { "Некорректный список IP" }
    }

    private fun writeCompiled(remoteBytes: ByteArray) {
        writeCompiled(JSONObject(String(remoteBytes, Charsets.UTF_8)))
    }

    private fun writeCompiled(root: JSONObject) {
        val compact = root.optJSONObject("proxyCurrent")
            ?: error("В пакете нет правил VPN")
        val rules = SmartRoutingRules(
            domainSuffixes = compact.stringSet("domainSuffixes"),
            domainKeywords = compact.stringSet("domainKeywords"),
            ipv4Cidrs = compact.stringSet("ipv4Cidrs"),
            ipv6Cidrs = compact.stringSet("ipv6Cidrs")
        )
        SmartRoutingRuleMerger.merge(rules, bundledServiceRules())
        compact.put("domainSuffixes", rules.domainSuffixes.toJsonArray())
        compact.put("domainKeywords", rules.domainKeywords.toJsonArray())
        compact.put("ipv4Cidrs", rules.ipv4Cidrs.toJsonArray())
        compact.put("ipv6Cidrs", rules.ipv6Cidrs.toJsonArray())
        root.put("clientRulesVersion", COMPILER_VERSION)
        root.put("clientRulesIdentity", compilerIdentity())
        root.put("rules", compileUserTrafficRules())
        writeAdBlockRules(root)
        writeAtomically(root.toString().toByteArray(Charsets.UTF_8))
    }

    private fun buildBundledFallback(): ByteArray {
        val rules = SmartRoutingRuleMerger.merge(SmartRoutingRules(), bundledServiceRules())
        require(rules.domainSuffixes.isNotEmpty() || rules.domainKeywords.isNotEmpty()) {
            "Встроенные правила маршрутизации недоступны"
        }
        return JSONObject()
            .put("schemaVersion", 1)
            .put("version", "bundled-$COMPILER_VERSION")
            .put("defaultAction", "direct")
            .put("clientRulesVersion", COMPILER_VERSION)
            .put("clientRulesIdentity", compilerIdentity())
            .put(
                "proxyCurrent",
                JSONObject()
                    .put("domainSuffixes", rules.domainSuffixes.toJsonArray())
                    .put("domainKeywords", rules.domainKeywords.toJsonArray())
                    .put("ipv4Cidrs", rules.ipv4Cidrs.toJsonArray())
                    .put("ipv6Cidrs", rules.ipv6Cidrs.toJsonArray())
            )
            .put("rules", compileUserTrafficRules())
            .also(::writeAdBlockRules)
            .toString()
            .toByteArray(Charsets.UTF_8)
    }

    private fun bundledServiceRules() = serviceCatalog.supportedServices.asSequence()
        .flatMap { serviceCatalog.rules(it).asSequence() }
        .asIterable()

    private fun JSONObject.stringSet(key: String): LinkedHashSet<String> {
        val values = linkedSetOf<String>()
        optJSONArray(key)?.let { array ->
            for (index in 0 until array.length()) {
                array.optString(index).trim().takeIf(String::isNotEmpty)?.let(values::add)
            }
        }
        return values
    }

    private fun Iterable<String>.toJsonArray() = JSONArray().also { array ->
        forEach(array::put)
    }

    private fun hasCurrentCompiledFile(): Boolean =
        preferences.getString(KEY_COMPILER_IDENTITY, null) == compilerIdentity() && routingFileExists()

    private fun hasUsableFile(): Boolean {
        if (!routingFileExists()) return false
        return runCatching {
            val root = JSONObject(String(routingFile.readFully(), Charsets.UTF_8))
            root.optInt("schemaVersion") == 1 &&
                root.optString("defaultAction") == "direct" &&
                root.optJSONObject("proxyCurrent")?.let { compact ->
                    (compact.optJSONArray("domainSuffixes")?.length() ?: 0) > 0 ||
                        (compact.optJSONArray("domainKeywords")?.length() ?: 0) > 0
                } == true
        }.getOrDefault(false)
    }

    private fun routingFileExists(): Boolean =
        routingFile.baseFile.isFile && routingFile.baseFile.length() > 0L

    private fun markCompilerCurrent() {
        preferences.edit()
            .putString(KEY_COMPILER_IDENTITY, compilerIdentity())
            .remove(LEGACY_KEY_COMPILER_VERSION)
            .apply()
    }

    private fun compilerIdentity(): String =
        smartRoutingCompilerIdentity(COMPILER_VERSION, serviceCatalog.revision)

    private fun notifyRoutingChanged() {
        synchronized(ROUTING_REVISION_LOCK) {
            val enginePreferences = context.getSharedPreferences(ENGINE_PREFERENCES, Context.MODE_PRIVATE)
            val revision = nextRoutingRevision(
                enginePreferences.getLong("routingChanged", 0L),
                System.currentTimeMillis()
            )
            enginePreferences.edit().putLong("routingChanged", revision).commit()
        }
    }

    private fun compileUserTrafficRules(): JSONArray = JSONArray().also { output ->
        for (rule in UserTrafficRuleCompiler.compile(_userTrafficRules.value)) {
            val condition = JSONObject()
                .put("type", rule.type.rawValue)
                .put("value", rule.value)
            output.put(
                JSONObject()
                    .put(rule.conditionKey, JSONArray().put(condition))
                    .put("action", rule.action)
            )
        }
    }

    private fun writeAdBlockRules(root: JSONObject) {
        val enabled = context.getSharedPreferences(ENGINE_PREFERENCES, Context.MODE_PRIVATE)
            .getBoolean(
                SystemTrafficRule.BLOCK_ADS.preferenceKey,
                SystemTrafficRule.BLOCK_ADS.defaultEnabled
            )
        if (!enabled) {
            root.remove(KEY_AD_BLOCK_RULES)
            return
        }
        val rules = SmartRoutingRuleMerger.merge(
            SmartRoutingRules(),
            serviceCatalog.rules(AD_BLOCK_SOURCE)
        )
        root.put(
            KEY_AD_BLOCK_RULES,
            JSONObject()
                .put("domainSuffixes", rules.domainSuffixes.toJsonArray())
                .put("domainKeywords", rules.domainKeywords.toJsonArray())
                .put("ipv4Cidrs", rules.ipv4Cidrs.toJsonArray())
                .put("ipv6Cidrs", rules.ipv6Cidrs.toJsonArray())
        )
    }

    private fun loadUserTrafficRules(): List<UserTrafficRule> {
        val encoded = preferences.getString(KEY_USER_TRAFFIC_RULES, null) ?: return emptyList()
        return runCatching {
            json.decodeFromString(ListSerializer(UserTrafficRule.serializer()), encoded)
                .take(MAX_USER_RULES)
                .mapNotNull { rule ->
                    runCatching { UserTrafficRuleValidator.validate(rule) }.getOrNull()
                }
        }.getOrDefault(emptyList())
    }

    @SuppressLint("ApplySharedPref")
    private fun persistAndCompileUserRules(updated: List<UserTrafficRule>) {
        val encoded = json.encodeToString(
            ListSerializer(UserTrafficRule.serializer()),
            updated
        )
        check(preferences.edit().putString(KEY_USER_TRAFFIC_RULES, encoded).commit()) {
            "Не удалось сохранить правила"
        }
        _userTrafficRules.value = updated
        recompileLocalRules()
    }

    /**
     * User and privacy rules must work before the first successful network sync.
     * When no server bundle exists yet, compile the bundled catalog immediately.
     */
    private fun recompileLocalRules() {
        try {
            if (routingFileExists()) {
                writeCompiled(routingFile.readFully())
            } else {
                writeAtomically(buildBundledFallback())
            }
            markCompilerCurrent()
            notifyRoutingChanged()
        } catch (failure: Throwable) {
            preferences.edit().remove(KEY_COMPILER_IDENTITY).commit()
            throw failure
        }
    }

    private fun writeAtomically(bytes: ByteArray) {
        val stream = routingFile.startWrite()
        try {
            stream.write(bytes)
            routingFile.finishWrite(stream)
        } catch (failure: Throwable) {
            routingFile.failWrite(stream)
            throw failure
        }
    }

    private companion object {
        private val ROUTING_REVISION_LOCK = Any()
        const val ROUTING_FILE = "routing.json"
        const val PREFERENCES = "smart_routing_sync"
        const val ENGINE_PREFERENCES = IDrugPreferences.ENGINE
        const val KEY_ETAG = "etag"
        const val KEY_SHA256 = "sha256"
        const val KEY_COMPILER_IDENTITY = "compiler_identity"
        const val LEGACY_KEY_COMPILER_VERSION = "compiler_version"
        const val COMPILER_VERSION = 2
        const val MAX_BUNDLE_BYTES = 12 * 1024 * 1024
        const val MAX_USER_RULES = 256
        const val KEY_USER_TRAFFIC_RULES = "user_traffic_rules"
        const val KEY_AD_BLOCK_RULES = "adBlock"
        const val AD_BLOCK_SOURCE = "ADBlock"
        const val MIN_DOMAIN_RULES = 1_000
        const val MAX_DOMAIN_RULES = 250_000
        const val MIN_IP_RULES = 100
        const val MAX_IP_RULES = 250_000
        val SHA256_PATTERN = Regex("[0-9a-f]{64}")
    }
}

internal fun smartRoutingCompilerIdentity(compilerVersion: Int, rulesRevision: String): String =
    "$compilerVersion:$rulesRevision"
