package pw.idrug.connections.connection

import android.content.SharedPreferences
import java.util.UUID
import kotlinx.serialization.json.Json

/** One platform transaction publishes both lightweight index and complete payload. */
internal class ProfileSnapshotStorage(private val preferences: SharedPreferences, private val json: Json) {
    fun metadata(name: String): StoredProfileMetadata? = preferences.getString(name, null)?.let {
        json.decodeFromString(StoredProfileMetadata.serializer(), it)
    }

    fun payload(name: String): StoredProfilePayload? = preferences.getString(payloadKey(name), null)?.let {
        json.decodeFromString(StoredProfilePayload.serializer(), it)
    }

    fun publish(name: String, metadata: StoredProfileMetadata, expectedRevision: String? = null) = synchronized(lock) {
        requireRevision(this.metadata(name), expectedRevision)
        val next = metadata.copy(payload = null, revision = UUID.randomUUID().toString())
        // Prepare/encode both values before commit. Encryption failure cannot publish either half.
        val editor = preferences.edit().putString(name, json.encodeToString(StoredProfileMetadata.serializer(), next))
        metadata.payload?.let {
            editor.putString(payloadKey(name), json.encodeToString(StoredProfilePayload.serializer(), it))
        }
        check(editor.commit()) { "Не удалось сохранить подписку" }
    }

    companion object {
        val lock = Any()
        private const val PREFIX = "__idrug_payload_v1__:"
        fun payloadKey(name: String): String = PREFIX + UUID.nameUUIDFromBytes(name.toByteArray(Charsets.UTF_8))
        fun isPayloadKey(name: String): Boolean = name.startsWith(PREFIX) &&
            runCatching { UUID.fromString(name.removePrefix(PREFIX)) }.isSuccess
        fun requireRevision(current: StoredProfileMetadata?, expected: String?) {
            check(expected == null || current?.revision == expected) { "Подписка была изменена во время обновления" }
        }
    }
}
