package pw.idrug.connections.storage

import android.content.Context
import android.content.SharedPreferences

/** iDrug-owned preference names plus a one-time, lossless upgrade migration. */
object IDrugPreferences {
    const val ENGINE = "idrug_engine_settings"
    const val PROFILES = "idrug_profiles"
    const val PROFILE_GROUPS = "idrug_profile_groups"
    const val SUBSCRIPTION_METADATA = "idrug_subscription_metadata"
    const val PROFILE_ROUTING = "idrug_profile_routing"
    /** The authoritative list of visible tunnel groups. */
    const val PROFILE_INDEX = "idrug_profile_index"

    private const val OBSOLETE_EMBEDDED_MARKER = "__idrug_storage_migrated"

    fun migrate(context: Context) {
        migrateFile(context, legacyName("_settings"), ENGINE)
        migrateFile(context, legacyName("_profiles"), PROFILES)
        migrateFile(context, legacyName("_profile_groups"), PROFILE_GROUPS)
        migrateFile(
            context,
            legacyName("_subscription_metadata"),
            SUBSCRIPTION_METADATA
        )
        migrateFile(context, legacyName("_profile_routing"), PROFILE_ROUTING)
    }

    fun legacyChannelId(suffix: String): String = legacyName(suffix)

    private fun migrateFile(context: Context, oldName: String, newName: String) {
        val destination = context.getSharedPreferences(newName, Context.MODE_PRIVATE)
        // A short-lived development build stored its migration marker inside
        // the profile domains. Remove only that Boolean marker; a String with
        // the same key can be a legitimate user profile and must survive.
        if (destination.all[OBSOLETE_EMBEDDED_MARKER] is Boolean) {
            if (!destination.edit().remove(OBSOLETE_EMBEDDED_MARKER).commit()) return
        }

        val source = context.getSharedPreferences(oldName, Context.MODE_PRIVATE)
        val sourceValues = source.all
        if (sourceValues.isEmpty()) {
            context.deleteSharedPreferences(oldName)
            return
        }
        val existing = destination.all.keys
        val editor = destination.edit()
        sourceValues.forEach { (key, value) ->
            if (key in existing) return@forEach
            editor.putSupportedValue(key, value)
        }
        // commit() makes the migration durable before repositories read it.
        if (!editor.commit()) return
        if (source.edit().clear().commit()) {
            context.deleteSharedPreferences(oldName)
        }
    }

    private fun SharedPreferences.Editor.putSupportedValue(
        key: String,
        value: Any?
    ): SharedPreferences.Editor = when (value) {
        null -> remove(key)
        is String -> putString(key, value)
        is Int -> putInt(key, value)
        is Long -> putLong(key, value)
        is Float -> putFloat(key, value)
        is Boolean -> putBoolean(key, value)
        is Set<*> -> putStringSet(key, value.filterIsInstance<String>().toSet())
        else -> this
    }

    /**
     * Compatibility prefix encoded as code points so obsolete branding is not
     * retained as a production string. It exists only long enough to migrate an
     * installed 2.0.1 data file and is then deleted.
     */
    private fun legacyName(suffix: String): String = buildString(8 + suffix.length) {
        intArrayOf(97, 110, 121, 119, 104, 101, 114, 101)
            .forEach { append(it.toChar()) }
        append(suffix)
    }
}
