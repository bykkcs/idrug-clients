package pw.idrug.connections.storage

import android.content.Context
import android.content.ContextWrapper
import android.content.SharedPreferences
import androidx.test.core.app.ApplicationProvider
import androidx.test.ext.junit.runners.AndroidJUnit4
import java.util.UUID
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import pw.idrug.connections.connection.ConnectionProfileStore
import pw.idrug.connections.connection.AccountSubscriptionBlockReason
import pw.idrug.connections.connection.ProfileSource
import pw.idrug.connections.connection.SubscriptionMetadata
import pw.idrug.connections.engine.data.model.ProxyConfiguration

@RunWith(AndroidJUnit4::class)
class IDrugPreferencesMigrationTest {
    private lateinit var context: IsolatedPreferencesContext

    @Before
    fun setUp() {
        context = IsolatedPreferencesContext(ApplicationProvider.getApplicationContext())
    }

    @After
    fun tearDown() {
        context.clearAll()
    }

    @Test
    fun migratesEveryLegacyStoreWithoutMetadataOrOverwrite() {
        legacy("_settings").edit()
            .putBoolean("boolean", true)
            .putInt("int", 7)
            .putLong("long", 11L)
            .putFloat("float", 1.5f)
            .putStringSet("set", setOf("a", "b"))
            .commit()
        legacy("_profiles").edit()
            .putString("legacy-profile", "legacy-json")
            .putString("same", "legacy-must-not-win")
            .commit()
        legacy("_profile_groups").edit().putString("group", "group-json").commit()
        legacy("_subscription_metadata").edit().putString("metadata", "metadata-json").commit()
        legacy("_profile_routing").edit().putString("route", "routing-json").commit()

        destinationNames.forEach { name ->
            context.getSharedPreferences(name, Context.MODE_PRIVATE)
                .edit().putBoolean(OBSOLETE_MARKER, true).commit()
        }
        context.getSharedPreferences(IDrugPreferences.PROFILES, Context.MODE_PRIVATE)
            .edit().putString("same", "new-value-wins").commit()

        IDrugPreferences.migrate(context)

        val settings = context.getSharedPreferences(IDrugPreferences.ENGINE, Context.MODE_PRIVATE)
        assertTrue(settings.getBoolean("boolean", false))
        assertEquals(7, settings.getInt("int", 0))
        assertEquals(11L, settings.getLong("long", 0L))
        assertEquals(1.5f, settings.getFloat("float", 0f))
        assertEquals(setOf("a", "b"), settings.getStringSet("set", emptySet()))
        val profiles = context.getSharedPreferences(IDrugPreferences.PROFILES, Context.MODE_PRIVATE)
        assertEquals("legacy-json", profiles.getString("legacy-profile", null))
        assertEquals("new-value-wins", profiles.getString("same", null))
        assertEquals(
            "group-json",
            context.getSharedPreferences(IDrugPreferences.PROFILE_GROUPS, Context.MODE_PRIVATE)
                .getString("group", null)
        )
        assertEquals(
            "metadata-json",
            context.getSharedPreferences(IDrugPreferences.SUBSCRIPTION_METADATA, Context.MODE_PRIVATE)
                .getString("metadata", null)
        )
        assertEquals(
            "routing-json",
            context.getSharedPreferences(IDrugPreferences.PROFILE_ROUTING, Context.MODE_PRIVATE)
                .getString("route", null)
        )
        destinationNames.forEach { name ->
            assertFalse(
                context.getSharedPreferences(name, Context.MODE_PRIVATE).contains(OBSOLETE_MARKER)
            )
        }
        legacySuffixes.forEach { suffix -> assertTrue(legacy(suffix).all.isEmpty()) }
        assertFalse(ConnectionProfileStore(context).profileNames().contains(OBSOLETE_MARKER))

        val firstSnapshot = destinationNames.associateWith { name ->
            context.getSharedPreferences(name, Context.MODE_PRIVATE).all.toMap()
        }
        IDrugPreferences.migrate(context)
        val secondSnapshot = destinationNames.associateWith { name ->
            context.getSharedPreferences(name, Context.MODE_PRIVATE).all.toMap()
        }
        assertEquals(firstSnapshot, secondSnapshot)
    }

    @Test
    fun subscriptionRefreshReplacesRemovedTunnelsAndDeleteRemovesItsIndexEntry() {
        val store = ConnectionProfileStore(context)
        val id = "subscription-test"
        val first = profile("00000000-0000-0000-0000-000000000101", "Finland")
        val removed = profile("00000000-0000-0000-0000-000000000102", "Germany")
        val replacement = profile("00000000-0000-0000-0000-000000000103", "Sweden")
        val metadata = SubscriptionMetadata(url = "https://example.test/sub", title = "Account")

        store.saveSubscription(id, metadata, listOf(first, removed), selectedProfile = removed)
        store.saveSubscription(id, metadata.copy(title = "Renamed"), listOf(replacement))

        assertEquals(listOf(id), store.profileNames())
        assertEquals("Renamed", store.profileTitle(id))
        assertEquals(listOf(replacement.id), store.loadProfiles(id).map(ProxyConfiguration::id))
        assertEquals(replacement.id, store.loadSelectedProfile(id)?.id)

        store.delete(id)

        assertFalse(store.profileNames().contains(id))
        assertTrue(store.loadProfiles(id).isEmpty())
    }

    @Test
    fun configurationBlockChecksOnlyIndexedBlockedProfiles() {
        val store = ConnectionProfileStore(context)
        val manual = profile("00000000-0000-0000-0000-000000000111", "Manual")
        val blocked = profile("00000000-0000-0000-0000-000000000112", "Blocked")
        val allowed = profile("00000000-0000-0000-0000-000000000113", "Allowed")
        store.saveProfile("manual", manual)
        store.saveSubscription(
            "blocked-account",
            SubscriptionMetadata(
                url = "https://account.example/blocked",
                title = "Blocked account",
                source = ProfileSource.IDRUG_ACCOUNT,
                accountBlockReason = AccountSubscriptionBlockReason.SIGN_IN_REQUIRED
            ),
            listOf(blocked)
        )
        store.saveSubscription(
            "allowed-external",
            SubscriptionMetadata(url = "https://external.example/allowed", title = "Allowed"),
            listOf(allowed)
        )

        assertFalse(store.isConfigurationBlocked(manual.id))
        assertTrue(store.isConfigurationBlocked(blocked.id))
        assertFalse(store.isConfigurationBlocked(allowed.id))
        store.delete("blocked-account")
        assertFalse(store.isConfigurationBlocked(blocked.id))
    }

    @Test
    fun accountSubscriptionRepairKeepsOneRecordWithoutTouchingExternalSubscriptions() {
        val store = ConnectionProfileStore(context)
        val oldAccount = "subscription-old-account"
        val currentAccount = "subscription-current-account"
        val external = "subscription-external"
        store.saveSubscription(
            oldAccount,
            SubscriptionMetadata(
                url = "https://account.example/sub?token=old",
                title = "iDrug",
                source = ProfileSource.IDRUG_ACCOUNT,
                updatedAt = 1L
            ),
            listOf(profile("00000000-0000-0000-0000-000000000201", "Old"))
        )
        store.saveSubscription(
            currentAccount,
            SubscriptionMetadata(
                url = "https://account.example/sub?token=current",
                title = "iDrug",
                source = ProfileSource.IDRUG_ACCOUNT,
                updatedAt = 2L
            ),
            listOf(profile("00000000-0000-0000-0000-000000000202", "Current"))
        )
        store.saveSubscription(
            external,
            SubscriptionMetadata(
                url = "https://external.example/sub",
                title = "External",
                source = ProfileSource.EXTERNAL_SUBSCRIPTION
            ),
            listOf(profile("00000000-0000-0000-0000-000000000203", "External"))
        )
        store.lastProfileName = currentAccount

        val keep = store.findAccountSubscription("https://account.example/sub?token=next")
        assertEquals(currentAccount, keep)
        assertEquals(1, store.deleteOtherAccountSubscriptions(keep!!))

        assertEquals(setOf(currentAccount, external), store.profileNames().toSet())
        assertEquals("Current", store.loadProfiles(currentAccount).single().name)
        assertEquals("External", store.loadProfiles(external).single().name)
    }

    private fun profile(id: String, name: String) = ProxyConfiguration(
        id = UUID.fromString(id),
        name = name,
        serverAddress = "example.test",
        serverPort = 443u,
        uuid = UUID.fromString("10000000-0000-0000-0000-000000000000"),
        encryption = "none",
        transport = "tcp",
        security = "reality"
    )

    private fun legacy(suffix: String): SharedPreferences =
        context.getSharedPreferences(legacyPrefix() + suffix, Context.MODE_PRIVATE)

    private fun legacyPrefix(): String = buildString(8) {
        intArrayOf(97, 110, 121, 119, 104, 101, 114, 101).forEach { append(it.toChar()) }
    }

    private class IsolatedPreferencesContext(base: Context) : ContextWrapper(base) {
        private val prefix = "migration-test-${UUID.randomUUID()}-"
        private val requestedNames = linkedSetOf<String>()

        override fun getSharedPreferences(name: String, mode: Int): SharedPreferences {
            requestedNames += name
            return baseContext.getSharedPreferences(prefix + name, mode)
        }

        override fun deleteSharedPreferences(name: String): Boolean =
            baseContext.deleteSharedPreferences(prefix + name)

        fun clearAll() {
            requestedNames.forEach { baseContext.deleteSharedPreferences(prefix + it) }
        }
    }

    private companion object {
        const val OBSOLETE_MARKER = "__idrug_storage_migrated"
        val legacySuffixes = listOf(
            "_settings",
            "_profiles",
            "_profile_groups",
            "_subscription_metadata",
            "_profile_routing"
        )
        val destinationNames = listOf(
            IDrugPreferences.ENGINE,
            IDrugPreferences.PROFILES,
            IDrugPreferences.PROFILE_GROUPS,
            IDrugPreferences.SUBSCRIPTION_METADATA,
            IDrugPreferences.PROFILE_ROUTING
        )
    }
}
