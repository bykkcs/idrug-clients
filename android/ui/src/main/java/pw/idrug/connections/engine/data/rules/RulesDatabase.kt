package pw.idrug.connections.engine.data.rules

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import android.util.AtomicFile
import pw.idrug.connections.BuildConfig
import pw.idrug.connections.engine.data.model.DomainRule
import pw.idrug.connections.engine.data.model.DomainRuleType
import pw.idrug.connections.vpn.logging.IDrugLogger
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * Read-only SQLite database for bundled routing rules.
 *
 * Tables:
 *  - `rules(source, type, value)` — domain/IP rules keyed by source name
 *  - `metadata(key, value)` — JSON-encoded lists and mappings
 */
class RulesDatabase private constructor(
    private val db: SQLiteDatabase?,
    val revision: String
) {

    fun loadRules(source: String): List<DomainRule> {
        val db = db ?: return emptyList()
        val out = mutableListOf<DomainRule>()
        db.rawQuery("SELECT type, value FROM rules WHERE source = ?", arrayOf(source)).use { c ->
            while (c.moveToNext()) {
                val type = DomainRuleType.fromRawValue(c.getInt(0)) ?: continue
                val value = c.getString(1) ?: continue
                out.add(DomainRule(type, value))
            }
        }
        return out
    }

    fun loadMetadata(key: String): String? {
        val db = db ?: return null
        db.rawQuery("SELECT value FROM metadata WHERE key = ?", arrayOf(key)).use { c ->
            return if (c.moveToNext()) c.getString(0) else null
        }
    }

    fun loadStringArray(key: String): List<String> {
        val json = loadMetadata(key) ?: return emptyList()
        return runCatching {
            val arr = JSONArray(json)
            List(arr.length()) { arr.getString(it) }
        }.getOrElse { emptyList() }
    }

    fun loadStringMap(key: String): Map<String, String> {
        val json = loadMetadata(key) ?: return emptyMap()
        return runCatching {
            val obj = JSONObject(json)
            buildMap(obj.length()) {
                val keys = obj.keys()
                while (keys.hasNext()) {
                    val k = keys.next()
                    put(k, obj.getString(k))
                }
            }
        }.getOrElse { emptyMap() }
    }

    companion object {
        private val logger = IDrugLogger("RulesDatabase")
        private const val DB_NAME = "Rules.db"
        private const val VERSION_FILE = "Rules.db.version"

        @Volatile private var instance: RulesDatabase? = null

        fun get(context: Context): RulesDatabase {
            instance?.let { return it }
            synchronized(this) {
                instance?.let { return it }
                val created = open(context.applicationContext)
                instance = created
                return created
            }
        }

        private fun open(context: Context): RulesDatabase {
            val target = File(context.filesDir, DB_NAME)
            val versionMarker = File(context.filesDir, VERSION_FILE)
            val assetSize: Long = try {
                context.assets.openFd(DB_NAME).use { it.length }
            } catch (_: Exception) { -1L }
            // The old marker contained only the SQLite file size. SQLite files commonly
            // keep the same page count after rule changes, so an app update could retain
            // an older Rules.db indefinitely. The monotonically increasing app version
            // makes every shipped asset revision explicit without hashing 2.8 MB on each
            // process start.
            val currentVersion = bundledRulesRevision(BuildConfig.VERSION_CODE, assetSize)
            val storedVersion = runCatching { versionMarker.readText() }.getOrNull()

            if (!target.exists() || storedVersion != currentVersion || target.length() != assetSize) {
                try {
                    copyAssetAtomically(context, target)
                    writeMarkerAtomically(versionMarker, currentVersion)
                } catch (e: Exception) {
                    logger.error("Failed to stage Rules.db from assets: $e")
                    return RulesDatabase(null, currentVersion)
                }
            }

            return try {
                val db = SQLiteDatabase.openDatabase(
                    target.absolutePath,
                    null,
                    SQLiteDatabase.OPEN_READONLY
                )
                RulesDatabase(db, currentVersion)
            } catch (e: Exception) {
                logger.error("Failed to open Rules.db: $e")
                RulesDatabase(null, currentVersion)
            }
        }

        internal fun bundledRulesRevision(versionCode: Int, assetSize: Long): String =
            "$versionCode:$assetSize"

        private fun copyAssetAtomically(context: Context, target: File) {
            val atomicFile = AtomicFile(target)
            val output = atomicFile.startWrite()
            try {
                context.assets.open(DB_NAME).use { input -> input.copyTo(output) }
                atomicFile.finishWrite(output)
            } catch (failure: Throwable) {
                atomicFile.failWrite(output)
                throw failure
            }
        }

        private fun writeMarkerAtomically(target: File, value: String) {
            val atomicFile = AtomicFile(target)
            val output = atomicFile.startWrite()
            try {
                output.write(value.toByteArray(Charsets.UTF_8))
                atomicFile.finishWrite(output)
            } catch (failure: Throwable) {
                atomicFile.failWrite(output)
                throw failure
            }
        }
    }
}
