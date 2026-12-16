package pw.idrug.connections.connection

import android.content.Context
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.network.SubscriptionFetcher
import pw.idrug.connections.engine.data.network.SubscriptionFetcher.FetchResult
import pw.idrug.connections.engine.data.network.SubscriptionFailure
import pw.idrug.connections.engine.data.network.SubscriptionProfileParser
import pw.idrug.connections.home.StoredProfileGroup
import pw.idrug.connections.home.groupLocations
import pw.idrug.connections.storage.IDrugPreferences
import pw.idrug.connections.util.runCatchingPreservingCancellation
import java.util.Locale
import java.net.URI
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.flow.StateFlow

data class ImportResult(val profileName: String, val profileCount: Int)

class ConnectionRepository(
    context: Context,
    val profileStore: ConnectionProfileStore,
    val controller: ConnectionController,
    private val smartRoutingRepository: SmartRoutingRepository
) {
    private val context = context.applicationContext
    private val externalRefresh = ExternalSubscriptionRefresh(
        subscriptionAccessMutex, profileStore::loadSubscriptionMetadata
    ) {
        val preferences = this.context.getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
        if (preferences.getBoolean(SubscriptionAutoUpdateScheduler.PREFERENCE_KEY, true)) {
            preferences.getInt(SubscriptionRefreshPolicy.INTERVAL_KEY, SubscriptionRefreshPolicy.DEFAULT_INTERVAL_HOURS)
        } else null
    }

    fun profileNames(): List<String> = profileStore.profileNames()

    fun externalSubscriptionNames(): List<String> = profileNames().filter { name ->
        profileStore.profileMetadata(name)?.effectiveSource == ProfileSource.EXTERNAL_SUBSCRIPTION
    }

    fun profiles(name: String): List<ProxyConfiguration> = profileStore.loadProfiles(name)

    fun selectedProfile(name: String): ProxyConfiguration? =
        profileStore.loadSelectedProfile(name)

    fun selectProfile(name: String, profile: ProxyConfiguration) {
        profileStore.selectProfile(name, profile)
        profileStore.lastProfileName = name
    }

    suspend fun import(rawInput: String): ImportResult = withContext(Dispatchers.IO) {
        val raw = rawInput.trim()
        require(raw.isNotBlank()) { "Вставьте ссылку подписки или подключения" }
        require(raw.length <= MAX_IMPORT_CHARS) { "Импортируемые данные слишком большие" }
        if (raw.startsWith("http://") || raw.startsWith("https://")) {
            val uri = URI(raw)
            require(uri.scheme.equals("https", ignoreCase = true)) {
                "Подписка должна использовать защищённую HTTPS-ссылку"
            }
            val name = saveFetchedSubscription(
                url = raw,
                source = ProfileSource.EXTERNAL_SUBSCRIPTION,
                existingName = profileStore.findSubscriptionByUrl(raw),
                fallbackTitle = uri.host?.substringBefore('.')?.replaceFirstChar(Char::uppercase)
                    ?: "Subscription"
            )
            profileStore.lastProfileName = name
            return@withContext ImportResult(name, profileStore.loadProfiles(name).size)
        }

        val document = SubscriptionProfileParser.parseDocument(raw)
        val profiles = document.profiles
        require(profiles.isNotEmpty()) { "Не удалось распознать поддерживаемое подключение" }
        validateFullProfiles(profiles, document.resources)
        profileStore.pinFullResources(document.resources).use {
            document.resources?.let(profileStore::saveFullResources)
            var firstName = ""
            profiles.forEachIndexed { index, profile ->
                val name = uniqueProfileName(profile.name.ifBlank { profile.serverAddress })
                profileStore.saveProfile(name, profile.copy(name = profile.name.ifBlank { name }))
                if (index == 0) firstName = name
            }
            profileStore.lastProfileName = firstName
            ImportResult(firstName, profiles.size)
        }
    }

    suspend fun syncSubscription(url: String): ImportResult = withContext(Dispatchers.IO) {
        import(url).also {
            runCatching { smartRoutingRepository.syncIfChanged() }
        }
    }

    suspend fun syncAccountSubscription(url: String, automatic: Boolean = false): ImportResult =
        accountSubscriptionSyncMutex.withLock {
            withContext(Dispatchers.IO) {
                val uri = URI(url)
                require(uri.scheme.equals("https", ignoreCase = true)) {
                    "Подписка должна использовать защищённую HTTPS-ссылку"
                }
                val name = saveFetchedSubscription(
                    url = url,
                    source = ProfileSource.IDRUG_ACCOUNT,
                    existingName = profileStore.findAccountSubscription(url),
                    fallbackTitle = "iDrug"
                )
                // Older builds could run two first-login syncs concurrently.
                // Only clean up after a complete replacement was committed, so
                // a failed refresh always preserves every last-known-good set.
                profileStore.deleteOtherAccountSubscriptions(name)
                runCatchingPreservingCancellation {
                    smartRoutingRepository.syncIfChanged(if (automatic) SMART_BACKGROUND_MIN_INTERVAL_MS else 0L)
                }
                ImportResult(name, profileStore.loadProfiles(name).size)
            }
        }

    /** Keeps cached account tunnels visible, but never usable by the wrong session. */
    suspend fun reconcileAccountSubscriptionAccess(
        currentAccountId: String?,
        currentUrl: String?,
        signedIn: Boolean,
        active: Boolean
    ): Boolean =
        accountSubscriptionSyncMutex.withLock {
            withContext(Dispatchers.IO) {
                val reasons = profileStore.accountSubscriptionNames().mapNotNull { name ->
                    val url = profileStore.loadSubscriptionMetadata(name)?.url
                        ?: return@mapNotNull null
                    name to accountSubscriptionBlockReason(
                        url, currentAccountId, currentUrl, signedIn, active
                    )
                }
                val changed = reasons.fold(false) { changed, (name, reason) ->
                    profileStore.setAccountBlockReason(name, reason) || changed
                }
                // Includes a dispatched cold start, before the service reports
                // isRunning. The controller owns desired as well as active work.
                reasons.forEach { (name, reason) ->
                    if (reason != null) controller.stopBlockedSubscription(name)
                }
                changed
            }
        }

    suspend fun refreshSubscription(name: String): ImportResult = withContext(Dispatchers.IO) {
        refreshExternal(name, automatic = false)
        ImportResult(name, profileStore.loadProfiles(name).size)
    }

    // Background callers only need to know whether a refresh took place.
    // Avoid decrypting and decoding the complete profile set just to count it.
    internal suspend fun refreshSubscriptionIfDue(name: String): Boolean = withContext(Dispatchers.IO) {
        refreshExternal(name, automatic = true)
    }

    private suspend fun refreshExternal(name: String, automatic: Boolean): Boolean =
        externalRefresh.refresh(name, automatic) { metadata ->
            saveFetchedSubscriptionLocked(
                url = metadata.url,
                source = metadata.source,
                existingName = name,
                fallbackTitle = metadata.title,
                expectedExistingUrl = metadata.url
            )
        }

    fun renameSubscription(name: String, title: String) {
        require(title.isNotBlank()) { "Введите название подписки" }
        profileStore.renameSubscription(name, title.trim())
    }

    fun changeSubscriptionUrl(name: String, url: String) {
        val uri = URI(url)
        require(uri.scheme.equals("https", ignoreCase = true) && !uri.host.isNullOrBlank()) {
            "Введите корректную HTTPS-ссылку"
        }
        val existing = profileStore.findSubscriptionByUrl(url)
        require(existing == null || existing == name) {
            "Такая подписка уже добавлена"
        }
        profileStore.updateSubscriptionUrl(name, url)
    }

    fun changeSubscriptionHwidMode(mode: SubscriptionHwidMode) {
        profileStore.subscriptionHwidMode = mode
    }

    fun externalSubscriptionsDueForAutomaticRefresh(
        now: Long = System.currentTimeMillis()
    ): List<String> = externalRefresh.due(profileNames(), now)

    suspend fun refreshSmartRouting(minIntervalMillis: Long = 0L): Boolean =
        smartRoutingRepository.syncIfChanged(minIntervalMillis)

    suspend fun prepareSmartRouting(allowNetwork: Boolean = true): Boolean =
        smartRoutingRepository.prepareForConnection(allowNetwork)

    val userTrafficRules: StateFlow<List<UserTrafficRule>>
        get() = smartRoutingRepository.userTrafficRules

    suspend fun upsertUserTrafficRule(rule: UserTrafficRule) =
        smartRoutingRepository.upsertUserTrafficRule(rule)

    suspend fun setUserTrafficRuleEnabled(id: String, enabled: Boolean) =
        smartRoutingRepository.setUserTrafficRuleEnabled(id, enabled)

    suspend fun deleteUserTrafficRule(id: String) =
        smartRoutingRepository.deleteUserTrafficRule(id)

    suspend fun moveUserTrafficRule(id: String, offset: Int) =
        smartRoutingRepository.moveUserTrafficRule(id, offset)

    suspend fun replaceUserTrafficRules(rules: List<UserTrafficRule>) =
        smartRoutingRepository.replaceUserTrafficRules(rules)

    suspend fun updateSystemTrafficRule(rule: SystemTrafficRule, enabled: Boolean) =
        smartRoutingRepository.updateSystemTrafficRule(rule, enabled)

    suspend fun delete(name: String) {
        if (controller.runningProfileName == name) controller.disconnect()
        profileStore.delete(name)
    }

    suspend fun deleteManual(name: String) {
        if (controller.runningProfileName == name) controller.disconnect()
        require(profileStore.deleteIfManual(name)) { "Удаление доступно только для ручного подключения" }
    }

    fun updateConfiguration(profileName: String, configuration: ProxyConfiguration): Boolean =
        profileStore.updateConfiguration(profileName, configuration)

    private suspend fun saveFetchedSubscription(
        url: String,
        source: ProfileSource,
        existingName: String?,
        fallbackTitle: String,
        expectedExistingUrl: String? = null
    ): String = subscriptionAccessMutex.withLock {
        saveFetchedSubscriptionLocked(url, source, existingName, fallbackTitle, expectedExistingUrl)
    }

    private suspend fun saveFetchedSubscriptionLocked(
        url: String,
        source: ProfileSource,
        existingName: String?,
        fallbackTitle: String,
        expectedExistingUrl: String? = null
    ): String {
        val existingSnapshot = existingName?.let { name ->
            checkNotNull(profileStore.subscriptionFetchSnapshot(name)) {
                "Подписка была удалена во время обновления"
            }
        }
        val existingMetadata = existingSnapshot?.metadata
        val expectedRevision = existingSnapshot?.revision
        val requestIdentity = profileStore.subscriptionIdentityForRequest()
        val validators = SubscriptionFetcher.CacheValidators(
                etag = existingMetadata?.takeUnless { it.deviceLimitBlocked }?.etag,
                lastModified = existingMetadata?.takeUnless { it.deviceLimitBlocked }?.lastModified
            ).scopedTo(
                storedIdentityRevision = existingMetadata?.validatorIdentityRevision,
                requestIdentityRevision = requestIdentity.validatorRevision
            )
        // The complete response is fetched and parsed before the first store mutation. Any typed
        // failure therefore leaves the last known-good tunnel set intact.
        val fetchResult = try {
            SubscriptionFetcher.fetch(
                urlString = url,
                requestIdentity = requestIdentity,
                validators = validators
            )
        } catch (failure: SubscriptionFailure) {
            if (failure.reason == pw.idrug.connections.engine.data.network.SubscriptionFailureReason.DEVICE_LIMIT_EXCEEDED &&
                existingName != null && profileStore.blockSubscriptionForDeviceLimit(
                    existingName, existingMetadata?.url ?: url, expectedRevision = expectedRevision)) {
                controller.stopBlockedSubscription(existingName)
                context.sendBroadcast(android.content.Intent(
                    SubscriptionAutoUpdateScheduler.ACTION_SUBSCRIPTIONS_UPDATED
                ).setPackage(context.packageName))
                withContext(Dispatchers.Main.immediate) {
                    pw.idrug.connections.Application.getLatencyTestCoordinator().cancelAll()
                }
            }
            if (existingName != null) {
                runCatching { profileStore.markSubscriptionRefreshFailed(existingName, url, System.currentTimeMillis()) }
                    .onFailure { pw.idrug.connections.vpn.logging.IDrugDiagnostics.warn("subscription refresh status could not be persisted") }
            }
            val retainedCount = existingName
                ?.let(profileStore::loadProfiles)
                ?.size
                ?: 0
            throw failure.retainingConfigurations(retainedCount)
        }
        val name = existingName ?: profileStore.newSubscriptionId()
        if (existingName != null) {
            check(profileStore.loadSubscriptionMetadata(name)?.url == existingMetadata?.url &&
                profileStore.loadSubscriptionMetadata(name) != null) {
                "Подписка была изменена во время обновления"
            }
        }
        if (expectedExistingUrl != null) {
            val current = profileStore.loadSubscriptionMetadata(name)
            check(current?.url == expectedExistingUrl) {
                "Подписка была изменена во время обновления"
            }
        }
        if (fetchResult is FetchResult.NotModified) {
            check(existingMetadata?.deviceLimitBlocked != true) {
                context.getString(pw.idrug.connections.R.string.subscription_device_limit_blocked)
            }
            check(existingMetadata != null) {
                "Сервер вернул 304 для новой подписки"
            }
            profileStore.markSubscriptionChecked(
                name = name,
                checkedAt = System.currentTimeMillis(),
                etag = fetchResult.etag,
                lastModified = fetchResult.lastModified,
                updateIntervalHours = fetchResult.updateIntervalHours,
                validatorIdentityRevision = requestIdentity.validatorRevision,
                expectedRevision = expectedRevision
            )
            return name
        }
        val fetched = (fetchResult as FetchResult.Modified).subscription
        val profiles = fetched.configurations.map { profile ->
            profile.copy(name = profile.name.ifBlank { profile.serverAddress })
        }
        require(profiles.isNotEmpty()) { "Подписка не содержит совместимых подключений" }
        validateFullProfiles(profiles, fetched.resources)
        // Publish immutable resources only after the selected backend accepts
        // the complete revision. Store CAS still decides whether it is current.
        val title = fetched.name?.takeIf(String::isNotBlank) ?: fallbackTitle
        // A VPN builder's UID list is immutable after establish(). Reapply only when
        // this subscription changes the current tunnel's effective application list.
        val command = controller.commandRevision()
        val activeId = controller.activeConfigurationId
        val activeKey = if (existingMetadata?.excludedApps != fetched.excludedApps &&
            activeId != null && controller.runningProfileName == name && controller.state() == ConnectionState.CONNECTED) {
            groupLocations(listOf(StoredProfileGroup(name, profileStore.loadProfiles(name), null)),
                null, name, activeId.toString(), Locale.ROOT)
                .flatMap { it.locations }.firstOrNull { it.connected }?.routingKey
        } else null
        val previousRouting = activeKey?.let { profileStore.loadRoutingSettings(it, name) }
        profileStore.pinFullResources(fetched.resources).use {
            fetched.resources?.let(profileStore::saveFullResources)
            profileStore.saveSubscription(
                name = name,
                info = SubscriptionMetadata(
                    url = url,
                    title = title,
                    upload = fetched.upload,
                    download = fetched.download,
                    total = fetched.total,
                    expire = fetched.expire,
                    description = fetched.description,
                    supportUrl = fetched.supportUrl,
                    websiteUrl = fetched.websiteUrl,
                    announce = fetched.announce,
                    announceUrl = fetched.announceUrl,
                    botUrl = fetched.botUrl,
                    excludedApps = fetched.excludedApps,
                    source = source,
                    etag = fetched.etag,
                    lastModified = fetched.lastModified,
                    updateIntervalHours = fetched.updateIntervalHours,
                    validatorIdentityRevision = requestIdentity.validatorRevision
                ),
                profiles = profiles,
                expectedRevision = expectedRevision
            )
        }
        if (activeKey != null && previousRouting != null && controller.commandRevision() == command) {
            val routing = profileStore.loadRoutingSettings(activeKey, name)
            val active = profileStore.loadProfiles(name).firstOrNull { it.id == activeId }
            if (active != null && routing.toApplicationRoutingSelection() != previousRouting.toApplicationRoutingSelection() &&
                controller.activeConfigurationId == activeId && controller.runningProfileName == name) {
                controller.connect(name, active, routing, expectedGeneration = command)
            }
        }
        return name
    }

    private fun validateFullProfiles(
        profiles: List<ProxyConfiguration>,
        resources: kotlinx.serialization.json.JsonObject?
    ) {
        val choice = pw.idrug.connections.engine.vpn.ProxyCoreChoice.fromPreference(
            context.getSharedPreferences(pw.idrug.connections.storage.IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
                .getString(pw.idrug.connections.engine.vpn.ProxyCoreChoice.PREFERENCE, null)
        )
        pw.idrug.connections.engine.data.network.FullProfileValidation.validate(profiles, resources, choice)
    }

    private fun uniqueProfileName(raw: String): String {
        val base = sanitizeName(raw)
        val existing = profileNames().toSet()
        if (base !in existing) return base
        var index = 2
        while (true) {
            val suffix = "_$index"
            val candidate = base.take(MAX_PROFILE_NAME - suffix.length) + suffix
            if (candidate !in existing) return candidate
            index++
        }
    }

    private fun sanitizeName(raw: String): String = raw
        .trim()
        .replace(Regex("[\\u0000-\\u001F/\\\\:*?\"<>|]"), "_")
        .replace(Regex("\\s+"), " ")
        .trim('.', '_', '-', ' ')
        .ifBlank { "iDrug" }
        .take(MAX_PROFILE_NAME)

    private companion object {
        /** Process-wide because an auth redirect can briefly create two repositories. */
        val accountSubscriptionSyncMutex = Mutex()
        val subscriptionAccessMutex = Mutex()
        const val MAX_PROFILE_NAME = 64
        const val MAX_IMPORT_CHARS = 4 * 1024 * 1024
        const val DEFAULT_UPDATE_INTERVAL_HOURS = 1L
        const val MAX_UPDATE_INTERVAL_HOURS = 24L * 30L
        const val MILLIS_PER_HOUR = 60L * 60L * 1000L
    }
}
