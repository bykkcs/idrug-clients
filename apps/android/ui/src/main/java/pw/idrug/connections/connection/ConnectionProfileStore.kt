package pw.idrug.connections.connection

import android.annotation.SuppressLint
import android.content.Context
import android.os.Build
import android.provider.Settings
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.engine.data.network.SubscriptionRequestIdentity
import pw.idrug.connections.engine.data.network.SubscriptionRequestIdentityFactory
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import pw.idrug.connections.storage.IDrugPreferences
import pw.idrug.connections.storage.EncryptedStringPreferences
import java.util.UUID
import pw.idrug.connections.engine.data.model.FullProfileIdentity

const val GLOBAL_APP_ROUTING_KEY = "__all_connections__"

enum class SubscriptionHwidMode {
    DISABLED,
    DEVICE,
    RANDOM
}

@Serializable
enum class ProfileSource {
    @SerialName("idrug_account") IDRUG_ACCOUNT,
    @SerialName("external_subscription") EXTERNAL_SUBSCRIPTION,
    @SerialName("manual") MANUAL
}

@Serializable
enum class AccountSubscriptionBlockReason { SIGN_IN_REQUIRED, RENEW_REQUIRED }

@Serializable
data class SubscriptionMetadata(
    val url: String,
    val title: String,
    val upload: Long? = null,
    val download: Long? = null,
    val total: Long? = null,
    val expire: Long? = null,
    val description: String? = null,
    val supportUrl: String? = null,
    val websiteUrl: String? = null,
    val announce: String? = null,
    val announceUrl: String? = null,
    val botUrl: String? = null,
    val updatedAt: Long = System.currentTimeMillis(),
    val lastRefreshFailureAt: Long? = null,
    val source: ProfileSource = ProfileSource.EXTERNAL_SUBSCRIPTION,
    val isNameCustomized: Boolean = false,
    val etag: String? = null,
    val lastModified: String? = null,
    val updateIntervalHours: Long? = null,
    /**
     * Opaque hash of the identity that received [etag]/[lastModified]. Null means legacy,
     * unpartitioned metadata and intentionally forces one unconditional refresh.
     */
    val validatorIdentityRevision: String? = null,
    /** Set only by an authoritative device-limit rejection, never by device counts. */
    val deviceLimitBlocked: Boolean = false,
    val accountBlockReason: AccountSubscriptionBlockReason? = null,
    val excludedApps: List<String>? = null
)

internal val SubscriptionMetadata.blocksConnection: Boolean
    get() = deviceLimitBlocked || accountBlockReason != null

/**
 * Metadata and its complete payload are committed together in one preference transaction.
 * Keeping the lightweight metadata separate avoids parsing all configs for a title/access check.
 */
@Serializable
data class StoredProfileMetadata(
    val title: String,
    val subscription: SubscriptionMetadata? = null,
    val source: ProfileSource = ProfileSource.MANUAL,
    /** Transient write payload; persisted under a separate key in the same atomic commit. */
    val payload: StoredProfilePayload? = null,
    val revision: String? = null,
    /** Publication journal: replay reference updates after interruption between preference files. */
    val identityReferencesPending: Boolean = false
) {
    val isSubscription: Boolean
        get() = subscription != null

    val effectiveSource: ProfileSource
        get() = subscription?.source ?: source
}

@Serializable
data class StoredProfilePayload(
    val profiles: List<ProxyConfiguration>,
    val selectedId: String,
    val migratedIds: Map<String, List<String>> = emptyMap()
) {
    val selected: ProxyConfiguration? get() = profiles.firstOrNull { it.id.toString() == selectedId }
}

data class SubscriptionFetchSnapshot(val metadata: SubscriptionMetadata, val revision: String)

/** A single read of one group. No decoded profiles are retained by the store. */
internal class ProfileReadSnapshot(
    val metadata: StoredProfileMetadata,
    val profiles: List<ProxyConfiguration>,
    val selected: ProxyConfiguration?,
    val migratedIds: Map<String, List<String>> = emptyMap()
)

internal inline fun ProfileSnapshotStorage.readGroup(
    name: String,
    legacy: (StoredProfileMetadata) -> ProfileReadSnapshot
): ProfileReadSnapshot? = synchronized(ProfileSnapshotStorage.lock) {
    val record = runCatching { metadata(name) }.getOrNull() ?: return null
    val group = payload(name) ?: return legacy(record)
    ProfileReadSnapshot(record, group.profiles, group.selected, group.migratedIds)
}

@Serializable
enum class AppRoutingMode {
    @SerialName("all") ALL,
    @SerialName("only") ONLY_SELECTED,
    @SerialName("except") EXCEPT_SELECTED,
    @SerialName("subscription") SUBSCRIPTION
}

@Serializable
data class AppRoutingSettings(
    val mode: AppRoutingMode = AppRoutingMode.ALL,
    val selectedApplications: List<String> = emptyList(),
    // Older editors persisted the inverse checkbox as "keepInVpn". Start those
    // subscriptions from the server defaults. Preserve explicit opt-ins made in this editor.
    @SerialName("manualVpnInclusions") val keepInVpn: List<String> = emptyList(),
    val extraExclusions: List<String> = emptyList()
)

internal fun resolveAppRouting(stored: AppRoutingSettings?, packages: List<String>?): AppRoutingSettings =
    if (stored != null && stored.mode != AppRoutingMode.SUBSCRIPTION) stored
    else {
        val overrides = stored?.keepInVpn.orEmpty()
        val extras = stored?.extraExclusions.orEmpty()
        val excluded = (packages.orEmpty() + extras).distinct() - overrides.toSet()
        AppRoutingSettings(AppRoutingMode.SUBSCRIPTION, excluded, overrides, extras)
    }

/** Reads the previous app's routing payload so existing installs migrate silently. */
@Serializable
private data class LegacyRoutingSettings(
    val includedApplications: List<String> = emptyList(),
    val excludedApplications: List<String> = emptyList()
)

/**
 * iDrug-owned persistence around the embedded proxy engine.
 *
 * Legacy storage is migrated before this repository is created, so every live
 * read/write is now owned by iDrug without losing subscriptions on upgrade.
 */
class ConnectionProfileStore(context: Context) {
    private val appContext = context.applicationContext
    private val fullResources = pw.idrug.connections.engine.data.network.FullProfileResources(
        java.io.File(appContext.noBackupFilesDir, "full-profile-resources"))

    fun saveFullResources(resources: kotlinx.serialization.json.JsonObject) = fullResources.put(resources)
    fun pinFullResources(resources: kotlinx.serialization.json.JsonObject?): AutoCloseable = fullResources.pin(
        resources?.let(pw.idrug.connections.engine.data.network.FullProfileResources::id))
    private val selectedProfiles =
        EncryptedStringPreferences.open(context, IDrugPreferences.PROFILES)
    private val profileGroups =
        EncryptedStringPreferences.open(context, IDrugPreferences.PROFILE_GROUPS)
    private val subscriptionMetadata =
        EncryptedStringPreferences.open(context, IDrugPreferences.SUBSCRIPTION_METADATA)
    private val appRouting =
        context.getSharedPreferences(IDrugPreferences.PROFILE_ROUTING, Context.MODE_PRIVATE)
    private val profileIndex =
        EncryptedStringPreferences.open(context, IDrugPreferences.PROFILE_INDEX)
    private val state = context.getSharedPreferences(STATE_PREFS, Context.MODE_PRIVATE)
    private val json = Json { ignoreUnknownKeys = true }
    private val snapshots = ProfileSnapshotStorage(profileIndex, json)

    init {
        synchronized(storeLock) {
            migrateLegacyIndex()
            migrateRoutingMetadata()
            migrateAtomicPayloads()
            reconcilePendingIdentityReferences()
        }
    }

    /** Capture before network I/O and compare inside the eventual publication transaction. */
    fun subscriptionRevision(name: String): String? = synchronized(storeLock) {
        loadMetadata(name)?.revision
    }

    fun subscriptionFetchSnapshot(name: String): SubscriptionFetchSnapshot? = synchronized(storeLock) {
        val record = loadMetadata(name) ?: return null
        val metadata = record.subscription ?: return null
        SubscriptionFetchSnapshot(metadata, checkNotNull(record.revision))
    }

    fun protectLegacyPayloads() {
        listOf(selectedProfiles, profileGroups, subscriptionMetadata, profileIndex)
            .forEach { it.migrateLegacyStrings() }
    }

    /** Returns persistent storage IDs, never display titles. */
    fun profileNames(): List<String> = profileIndex.keys()
        .asSequence()
        .filter { it != KEY_INDEX_MIGRATED && !isPayloadKey(it) }
        .filter { loadMetadata(it) != null }
        .sorted()
        .toList()

    fun profileTitle(name: String): String = loadMetadata(name)?.title ?: name

    fun profileMetadata(name: String): StoredProfileMetadata? = loadMetadata(name)

    fun isSubscription(name: String): Boolean = loadMetadata(name)?.isSubscription == true

    fun isConnectionBlocked(name: String): Boolean =
        loadMetadata(name)?.subscription?.blocksConnection == true

    fun setAccountBlockReason(name: String, reason: AccountSubscriptionBlockReason?): Boolean = synchronized(storeLock) {
        val metadata = loadMetadata(name) ?: return false
        if (metadata.effectiveSource != ProfileSource.IDRUG_ACCOUNT) return false
        val subscription = metadata.subscription ?: return false
        if (subscription.accountBlockReason == reason) return false
        saveMetadata(name, metadata.copy(subscription = subscription.copy(accountBlockReason = reason)))
        true
    }

    fun isConfigurationBlocked(id: UUID): Boolean = profileNames().any { name ->
        val subscription = loadMetadata(name)?.subscription ?: return@any false
        subscription.blocksConnection && loadProfiles(name).any { it.id == id }
    }

    fun blockSubscriptionForDeviceLimit(name: String, expectedUrl: String, expectedRevision: String? = null): Boolean = synchronized(storeLock) {
        val metadata = loadMetadata(name) ?: return false
        if (expectedRevision != null && metadata.revision != expectedRevision) return false
        val subscription = metadata.subscription ?: return false
        if (subscription.url != expectedUrl) return false
        saveMetadata(name, metadata.copy(subscription = subscription.copy(deviceLimitBlocked = true)))
        true
    }

    fun findSubscriptionByUrl(url: String): String? = profileNames().firstOrNull {
        loadMetadata(it)?.subscription?.url == url
    }

    /** A tokenized URL from a different account must never reuse its profile. */
    fun findAccountSubscription(url: String): String? = accountSubscriptionNames().firstOrNull {
        loadMetadata(it)?.subscription?.url == url
    }

    fun accountSubscriptionNames(): List<String> = profileNames().filter {
        loadMetadata(it)?.effectiveSource == ProfileSource.IDRUG_ACCOUNT
    }

    /** Removes only duplicate records for the same URL, never another account's cache. */
    fun deleteOtherAccountSubscriptions(keepName: String): Int = synchronized(storeLock) {
        val keepUrl = loadMetadata(keepName)?.subscription?.url ?: return 0
        val duplicates = profileNames().filter { name ->
            name != keepName &&
                loadMetadata(name)?.effectiveSource == ProfileSource.IDRUG_ACCOUNT &&
                loadMetadata(name)?.subscription?.url == keepUrl
        }
        duplicates.forEach(::delete)
        return duplicates.size
    }

    fun newSubscriptionId(): String = "subscription-${UUID.randomUUID()}"

    fun contains(name: String): Boolean = loadSelectedProfile(name) != null

    internal fun readGroup(name: String): ProfileReadSnapshot? = snapshots.readGroup(name) { record ->
        val selected = legacySelectedProfile(name)
        ProfileReadSnapshot(record, legacyProfiles(name) { selected }, selected)
    }

    fun loadSelectedProfile(name: String): ProxyConfiguration? = synchronized(storeLock) {
        loadMetadata(name) ?: return null
        loadPayload(name)?.let { return it.selected }
        return legacySelectedProfile(name)
    }

    private fun legacySelectedProfile(name: String): ProxyConfiguration? {
        val raw = selectedProfiles.getString(name, null) ?: return null
        return runCatching { json.decodeFromString(ProxyConfiguration.serializer(), raw) }.getOrNull()
    }

    fun saveProfile(name: String, profile: ProxyConfiguration): Unit = synchronized(storeLock) {
        check(!profileIndex.contains(name) && !isPayloadKey(name)) { "Подключение с таким названием уже существует" }
        val profiles = FullProfileIdentity.assign(normalizeRoutingMetadata(listOf(profile)), name)
        saveMetadata(name, StoredProfileMetadata(title = name, source = ProfileSource.MANUAL,
            payload = StoredProfilePayload(profiles, profiles.single().id.toString())))
        collectFullResources(name, profiles)
    }

    fun saveSubscription(
        name: String,
        info: SubscriptionMetadata,
        profiles: List<ProxyConfiguration>,
        selectedProfile: ProxyConfiguration? = null,
        expectedRevision: String? = null
    ): Unit = synchronized(storeLock) {
        require(profiles.isNotEmpty()) { "Подписка не содержит подключений" }
        reconcilePendingIdentityReferences()
        val previous = readGroup(name)
        requireCurrentRevision(previous?.metadata, expectedRevision)
        val previousProfiles = previous?.profiles.orEmpty()
        val normalizedProfiles = FullProfileIdentity.assign(normalizeRoutingMetadata(
            profiles = profiles, previousProfiles = previousProfiles), name)
        val migratedIds = identityReplacements(previousProfiles, normalizedProfiles)
        val existing = previous?.metadata?.subscription
        val persistedInfo = if (existing?.isNameCustomized == true && !info.isNameCustomized) {
            info.copy(title = existing.title, isNameCustomized = true)
        } else info
        val selected = FullProfileIdentity.selectedReplacement(
            normalizedProfiles, selectedProfile ?: previous?.selected) ?: normalizedProfiles.first()
        saveMetadata(name, StoredProfileMetadata(title = persistedInfo.title,
            subscription = persistedInfo, source = persistedInfo.source,
            payload = StoredProfilePayload(normalizedProfiles, selected.id.toString(), migratedIds),
            identityReferencesPending = migratedIds.isNotEmpty()))
        reconcilePendingIdentityReferences()
        collectFullResources(name, normalizedProfiles)
    }

    fun renameSubscription(name: String, title: String): Unit = synchronized(storeLock) {
        val metadata = loadMetadata(name) ?: return
        val subscription = metadata.subscription ?: return
        val updated = subscription.copy(title = title, isNameCustomized = true)
        saveMetadata(name, metadata.copy(title = title, subscription = updated, source = updated.source))
    }

    fun updateSubscriptionUrl(name: String, url: String): Unit = synchronized(storeLock) {
        val metadata = loadMetadata(name) ?: return
        val subscription = metadata.subscription ?: return
        val updated = subscription.copy(url = url, updatedAt = System.currentTimeMillis(),
            etag = null, lastModified = null, validatorIdentityRevision = null, lastRefreshFailureAt = null)
        saveMetadata(name, metadata.copy(subscription = updated, source = updated.source))
    }

    fun markSubscriptionChecked(
        name: String,
        checkedAt: Long,
        etag: String?,
        lastModified: String?,
        updateIntervalHours: Long?,
        validatorIdentityRevision: String,
        expectedRevision: String? = null
    ): Unit = synchronized(storeLock) {
        val metadata = loadMetadata(name)
        requireCurrentRevision(metadata, expectedRevision)
        val current = metadata ?: return
        val subscription = current.subscription ?: return
        val updated = subscription.copy(updatedAt = checkedAt, lastRefreshFailureAt = null,
            etag = etag ?: subscription.etag, lastModified = lastModified ?: subscription.lastModified,
            updateIntervalHours = updateIntervalHours ?: subscription.updateIntervalHours,
            validatorIdentityRevision = validatorIdentityRevision)
        saveMetadata(name, current.copy(subscription = updated, source = updated.source))
    }

    /** Records only a timestamp, never a server response or credential-bearing URL in an error. */
    fun markSubscriptionRefreshFailed(name: String, expectedUrl: String, at: Long): Unit = synchronized(storeLock) {
        val metadata = loadMetadata(name) ?: return
        val subscription = metadata.subscription ?: return
        if (subscription.url != expectedUrl) return
        saveMetadata(name, metadata.copy(subscription = subscription.copy(lastRefreshFailureAt = at)))
    }

    fun updateConfiguration(name: String, updated: ProxyConfiguration): Boolean = synchronized(storeLock) {
        val group = readGroup(name) ?: return false
        val profiles = group.profiles
        val index = profiles.indexOfFirst { it.id == updated.id }
        if (index < 0) return false
        val normalized = normalizeRoutingMetadata(listOf(updated), listOf(profiles[index])).single()
        val next = profiles.toMutableList().also { it[index] = normalized }
        val selected = group.selected?.id?.toString() ?: next.first().id.toString()
        saveMetadata(name, group.metadata.copy(payload = StoredProfilePayload(next, selected, group.migratedIds)))
        collectFullResources(name, next)
        if (selected == updated.id.toString()) lastProfileName = name
        true
    }

    fun loadProfiles(name: String): List<ProxyConfiguration> = synchronized(storeLock) {
        loadMetadata(name) ?: return emptyList()
        loadPayload(name)?.let { return it.profiles }
        return legacyProfiles(name)
    }

    private inline fun legacyProfiles(
        name: String,
        fallback: () -> ProxyConfiguration? = { legacySelectedProfile(name) }
    ): List<ProxyConfiguration> {
        val raw = profileGroups.getString(name, null) ?: return listOfNotNull(fallback())
        return runCatching { json.decodeFromString(ListSerializer(ProxyConfiguration.serializer()), raw) }
            .getOrDefault(emptyList())
    }

    fun loadSubscriptionMetadata(name: String): SubscriptionMetadata? = loadMetadata(name)?.subscription

    fun selectProfile(name: String, profile: ProxyConfiguration): Unit = synchronized(storeLock) {
        val group = readGroup(name) ?: error("Подписка была удалена")
        val selected = FullProfileIdentity.selectedReplacement(group.profiles, profile)
            ?: error("Подключение изменилось. Обновите список")
        saveMetadata(name, group.metadata.copy(payload = StoredProfilePayload(group.profiles,
            selected.id.toString(), group.migratedIds)))
    }

    private fun requireCurrentRevision(metadata: StoredProfileMetadata?, expected: String?) {
        ProfileSnapshotStorage.requireRevision(metadata, expected)
    }

    // Called under storeLock immediately after publication. Reuse the committed
    // group and retain only resource IDs while visiting the other groups.
    private fun collectFullResources(
        publishedName: String? = null,
        published: List<ProxyConfiguration> = emptyList()
    ) {
        val referenced = mutableSetOf<String>()
        for (name in profileNames()) {
            val profiles = if (name == publishedName) published else loadProfiles(name)
            profiles.mapNotNullTo(referenced) { it.fullProfile?.resourcesId }
        }
        fullResources.collect(referenced)
    }

    fun routingKey(profileName: String, locationKey: String): String =
        "$profileName::$locationKey"

    fun loadRoutingSettings(key: String, legacyProfileName: String? = null): AppRoutingSettings {
        val raw = appRouting.getString(key, null)
            ?: if (key != GLOBAL_APP_ROUTING_KEY) {
                appRouting.getString(GLOBAL_APP_ROUTING_KEY, null)
            } else {
                null
            }
            ?: legacyProfileName?.let { appRouting.getString(it, null) }
        val stored = raw?.let(::decodeRoutingSettings)
        return resolveAppRouting(stored, legacyProfileName?.let(::loadSubscriptionMetadata)?.excludedApps)
    }

    private fun decodeRoutingSettings(raw: String): AppRoutingSettings =
        runCatching {
            val fields = json.parseToJsonElement(raw) as kotlinx.serialization.json.JsonObject
            require("includedApplications" !in fields && "excludedApplications" !in fields)
            json.decodeFromString(AppRoutingSettings.serializer(), raw)
        }.getOrElse {
            runCatching {
                val legacy = json.decodeFromString(LegacyRoutingSettings.serializer(), raw)
                when {
                    legacy.excludedApplications.isNotEmpty() -> AppRoutingSettings(
                        mode = AppRoutingMode.EXCEPT_SELECTED,
                        selectedApplications = legacy.excludedApplications.distinct().sorted()
                    )
                    legacy.includedApplications.isNotEmpty() -> AppRoutingSettings(
                        mode = AppRoutingMode.ONLY_SELECTED,
                        selectedApplications = legacy.includedApplications.distinct().sorted()
                    )
                    else -> AppRoutingSettings()
                }
            }.getOrDefault(AppRoutingSettings())
        }

    fun saveRoutingSettings(key: String, settings: AppRoutingSettings) {
        check(
            appRouting.edit()
                .putString(key, json.encodeToString(AppRoutingSettings.serializer(), settings))
                .commit()
        )
    }

    fun saveRoutingSettingsForAll(
        connectionKeys: Iterable<String>,
        settings: AppRoutingSettings
    ) {
        val encoded = json.encodeToString(AppRoutingSettings.serializer(), settings)
        val editor = appRouting.edit().putString(GLOBAL_APP_ROUTING_KEY, encoded)
        connectionKeys
            .filter { it.isNotBlank() && it != GLOBAL_APP_ROUTING_KEY }
            .distinct()
            .forEach { editor.putString(it, encoded) }
        check(editor.commit())
    }

    fun delete(name: String): Unit = synchronized(storeLock) {
        check(profileIndex.edit().remove(name).remove(payloadKey(name)).commit())
        selectedProfiles.edit().remove(name).commit()
        profileGroups.edit().remove(name).commit()
        subscriptionMetadata.edit().remove(name).commit()
        appRouting.edit().apply {
            remove(name)
            appRouting.all.keys
                .filter { it.startsWith("$name::") }
                .forEach(::remove)
        }.commit()
        if (lastProfileName == name) lastProfileName = null
        collectFullResources()
    }

    fun deleteIfManual(name: String): Boolean = synchronized(storeLock) {
        if (loadMetadata(name)?.effectiveSource != ProfileSource.MANUAL) return false
        delete(name)
        true
    }

    private fun loadMetadata(name: String): StoredProfileMetadata? {
        return runCatching { snapshots.metadata(name) }.getOrNull()
    }

    private fun saveMetadata(name: String, metadata: StoredProfileMetadata) {
        snapshots.publish(name, metadata)
    }

    private fun loadPayload(name: String): StoredProfilePayload? = snapshots.payload(name)

    private fun payloadKey(name: String): String = ProfileSnapshotStorage.payloadKey(name)
    private fun isPayloadKey(name: String): Boolean = ProfileSnapshotStorage.isPayloadKey(name)

    /**
     * Existing installs used the union of several preference files as their
     * menu. Migrate once into an explicit index without renaming old IDs, which
     * keeps the selected tunnel and per-app routing intact after the update.
     */
    private fun migrateLegacyIndex() {
        if (profileIndex.getBoolean(KEY_INDEX_MIGRATED, false)) return
        val legacyNames = buildSet {
            addAll(selectedProfiles.all.keys)
            addAll(profileGroups.all.keys)
            addAll(subscriptionMetadata.all.keys)
        }
        val editor = profileIndex.edit()
        legacyNames.forEach { name ->
            if (profileIndex.contains(name)) return@forEach
            // Metadata alone is not a tunnel. Old interrupted writes could
            // leave it behind; do not revive such entries in the new menu.
            if (legacyProfiles(name).isEmpty()) return@forEach
            val subscription = legacySubscriptionMetadata(name)
            editor.putString(
                name,
                json.encodeToString(
                    StoredProfileMetadata.serializer(),
                    StoredProfileMetadata(
                        title = subscription?.title ?: name,
                        subscription = subscription,
                        source = subscription?.source ?: ProfileSource.MANUAL
                    )
                )
            )
        }
        check(editor.putBoolean(KEY_INDEX_MIGRATED, true).commit())
    }

    /**
     * Older builds inferred Smart behaviour from the visible label every time
     * a tunnel was used. Persist that inference once, then keep it independent
     * from future server-side renames and preserve stable profile IDs.
     */
    private fun migrateRoutingMetadata() {
        if (state.getBoolean(KEY_ROUTING_METADATA_MIGRATED, false)) return
        val serializer = ListSerializer(ProxyConfiguration.serializer())
        profileNames().forEach { name ->
            val group = readGroup(name) ?: return@forEach
            val profiles = group.profiles
            if (profiles.isEmpty()) return@forEach
            val normalized = normalizeRoutingMetadata(profiles)
            if (normalized != profiles && profileGroups.contains(name)) {
                check(profileGroups.edit()
                    .putString(name, json.encodeToString(serializer, normalized))
                    .commit())
            }
            val selected = group.selected
            val normalizedSelected = selected?.let { current ->
                normalized.firstOrNull {
                    it.id == current.id || it.contentEquals(current)
                }
            } ?: normalized.first()
            if (selected != normalizedSelected) {
                check(selectedProfiles.edit()
                    .putString(
                        name,
                        json.encodeToString(
                            ProxyConfiguration.serializer(),
                            normalizedSelected
                        )
                    )
                    .commit())
            }
        }
        check(state.edit().putBoolean(KEY_ROUTING_METADATA_MIGRATED, true).commit())
    }

    private fun migrateAtomicPayloads() {
        if (state.getBoolean(KEY_ATOMIC_PAYLOADS_MIGRATED, false)) return
        val identityChanges = linkedMapOf<String, MutableSet<String>>()
        profileNames().forEach { name ->
            val metadata = loadMetadata(name) ?: return@forEach
            val payload = loadPayload(name)
            payload?.migratedIds?.forEach { (before, after) ->
                identityChanges.getOrPut(before) { linkedSetOf() }.addAll(after)
            }
            if (payload != null && metadata.revision != null) return@forEach
            val old = payload?.profiles ?: legacyProfiles(name)
            if (old.isEmpty()) return@forEach
            val profiles = FullProfileIdentity.assign(old, name)
            val migrated = linkedMapOf<String, MutableSet<String>>()
            old.forEach { before ->
                FullProfileIdentity.selectedReplacement(profiles, before)?.let { after ->
                    identityChanges.getOrPut(before.id.toString()) { linkedSetOf() }.add(after.id.toString())
                    migrated.getOrPut(before.id.toString()) { linkedSetOf() }.add(after.id.toString())
                }
            }
            val previous = if (payload == null) legacySelectedProfile(name) else payload.selected
            val selected = FullProfileIdentity.selectedReplacement(profiles, previous) ?: profiles.first()
            saveMetadata(name, metadata.copy(payload = StoredProfilePayload(profiles, selected.id.toString(),
                migrated.mapValues { it.value.toList() })))
        }
        if (identityChanges.isNotEmpty()) {
            migrateLatencyReferences(identityChanges.mapValues { it.value.toList() })
        }
        check(state.edit().putBoolean(KEY_ATOMIC_PAYLOADS_MIGRATED, true).commit())
    }

    private fun identityReplacements(before: List<ProxyConfiguration>, after: List<ProxyConfiguration>): Map<String, List<String>> {
        val changes = linkedMapOf<String, MutableSet<String>>()
        before.forEach { old ->
            FullProfileIdentity.selectedReplacement(after, old)?.let { next ->
                if (old.id != next.id) changes.getOrPut(old.id.toString()) { linkedSetOf() }.add(next.id.toString())
            }
        }
        return changes.mapValues { it.value.toList() }
    }

    /** Snapshot and references use different platform files; a persisted journal makes replay safe. */
    private fun reconcilePendingIdentityReferences() {
        val pending = profileNames().mapNotNull { name ->
            loadMetadata(name)?.takeIf { it.identityReferencesPending }?.let { name to it }
        }
        if (pending.isEmpty()) return
        val changes = linkedMapOf<String, List<String>>()
        pending.forEach { (name, _) -> loadPayload(name)?.migratedIds?.forEach { (old, next) ->
            // Names are sorted like the pre-migration lookup: one old choice stays one choice.
            changes.putIfAbsent(old, next)
        } }
        migrateLatencyReferences(changes)
        pending.forEach { (name, metadata) ->
            saveMetadata(name, metadata.copy(identityReferencesPending = false))
        }
    }

    private fun migrateLatencyReferences(changes: Map<String, List<String>>) {
        val prefs = appContext.getSharedPreferences(ProfileIdentityReferences.LATENCY_PREFERENCES, Context.MODE_PRIVATE)
        val values = prefs.getStringSet(ProfileIdentityReferences.LATENCY_RESULTS, emptySet()).orEmpty()
        val migrated = ProfileIdentityReferences.latency(values, changes)
        if (migrated != values) check(prefs.edit().putStringSet(ProfileIdentityReferences.LATENCY_RESULTS, migrated).commit())
    }

    private fun legacySubscriptionMetadata(name: String): SubscriptionMetadata? {
        val raw = subscriptionMetadata.getString(name, null) ?: return null
        return runCatching {
            json.decodeFromString(SubscriptionMetadata.serializer(), raw)
        }.getOrNull()
    }

    var lastProfileName: String?
        get() = state.getString(KEY_LAST_PROFILE, null)
        set(value) {
            state.edit().apply {
                if (value.isNullOrBlank()) remove(KEY_LAST_PROFILE) else putString(KEY_LAST_PROFILE, value)
            }.apply()
        }

    var runningProfileName: String?
        get() = state.getString(KEY_RUNNING_PROFILE, null)
        set(value) {
            state.edit().apply {
                if (value.isNullOrBlank()) remove(KEY_RUNNING_PROFILE) else putString(KEY_RUNNING_PROFILE, value)
            }.apply()
        }

    var subscriptionHwidMode: SubscriptionHwidMode
        get() = runCatching {
            SubscriptionHwidMode.valueOf(
                state.getString(
                    KEY_SUBSCRIPTION_HWID_MODE,
                    SubscriptionHwidMode.DEVICE.name
                ).orEmpty()
            )
        }.getOrDefault(SubscriptionHwidMode.DEVICE)
        set(value) {
            if (value == subscriptionHwidMode) return
            val nextRevision = state.getLong(KEY_SUBSCRIPTION_IDENTITY_REVISION, 0L) + 1L
            check(
                state.edit()
                    .putString(KEY_SUBSCRIPTION_HWID_MODE, value.name)
                    .putLong(KEY_SUBSCRIPTION_IDENTITY_REVISION, nextRevision)
                    .commit()
            )
            if (value == SubscriptionHwidMode.RANDOM) randomSubscriptionHwid()
        }

    // Explicit user choice in Settings. ANDROID_ID is the only non-privileged,
    // app-scoped device identifier Android exposes for this purpose.
    @SuppressLint("HardwareIds")
    fun subscriptionIdentityForRequest(): SubscriptionRequestIdentity {
        val identityRevision = state.getLong(KEY_SUBSCRIPTION_IDENTITY_REVISION, 0L)
        return when (subscriptionHwidMode) {
            SubscriptionHwidMode.DISABLED ->
                SubscriptionRequestIdentityFactory.disabled(
                    appVersion = BuildConfig.VERSION_NAME,
                    revision = identityRevision
                )
            SubscriptionHwidMode.DEVICE -> Settings.Secure.getString(
                appContext.contentResolver,
                Settings.Secure.ANDROID_ID
            )?.takeIf(::isValidSubscriptionHwid)?.let { hwid ->
                SubscriptionRequestIdentityFactory.real(
                    appVersion = BuildConfig.VERSION_NAME,
                    hwid = hwid,
                    osVersion = Build.VERSION.RELEASE,
                    deviceManufacturer = Build.MANUFACTURER,
                    deviceModel = Build.MODEL,
                    revision = identityRevision
                )
            } ?: SubscriptionRequestIdentityFactory.disabled(
                appVersion = BuildConfig.VERSION_NAME,
                revision = identityRevision
            )
            SubscriptionHwidMode.RANDOM -> SubscriptionRequestIdentityFactory.substitute(
                appVersion = BuildConfig.VERSION_NAME,
                hwid = randomSubscriptionHwid(),
                revision = identityRevision
            )
        }
    }

    private fun randomSubscriptionHwid(): String {
        state.getString(KEY_RANDOM_SUBSCRIPTION_HWID, null)
            ?.takeIf(::isValidSubscriptionHwid)
            ?.let { return it }
        val generated = UUID.randomUUID().toString()
        check(state.edit().putString(KEY_RANDOM_SUBSCRIPTION_HWID, generated).commit())
        return generated
    }

    private companion object {
        val storeLock = ProfileSnapshotStorage.lock
        const val STATE_PREFS = "idrug_connection_state"
        const val KEY_LAST_PROFILE = "last_profile"
        const val KEY_RUNNING_PROFILE = "running_profile"
        const val KEY_SUBSCRIPTION_HWID_MODE = "subscription_hwid_mode"
        const val KEY_RANDOM_SUBSCRIPTION_HWID = "random_subscription_hwid"
        const val KEY_SUBSCRIPTION_IDENTITY_REVISION = "subscription_identity_revision"
        const val KEY_INDEX_MIGRATED = "index_migrated"
        const val KEY_ROUTING_METADATA_MIGRATED = "routing_metadata_migrated_v1"
        const val KEY_ATOMIC_PAYLOADS_MIGRATED = "atomic_profile_payloads_v1"
    }
}

internal fun isValidSubscriptionHwid(value: String): Boolean =
    value.isNotEmpty() && value.length <= 36 && value.all { it.code in 0x21..0x7E }
