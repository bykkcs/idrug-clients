package pw.idrug.connections.connection

import android.content.SharedPreferences
import java.lang.reflect.Proxy
import kotlinx.serialization.json.Json
import org.junit.Assert.*
import org.junit.Test
import pw.idrug.connections.engine.data.model.ProxyConfiguration
import pw.idrug.connections.storage.EncryptedStringPreferences
import pw.idrug.connections.storage.PreferenceCipher

class ProfileSnapshotStorageTest {
    private class Fixture {
        val values = linkedMapOf<String, Any?>()
        var commits = 0
        var failPayloadEncryption = false
        @Suppress("UNCHECKED_CAST")
        private fun <T> proxy(type: Class<T>, handler: (Any, String, Array<out Any?>) -> Any?): T =
            Proxy.newProxyInstance(type.classLoader, arrayOf(type)) { self, method, args ->
                handler(self, method.name, args ?: emptyArray())
            } as T
        private fun editor(): SharedPreferences.Editor {
            val pending = linkedMapOf<String, Any?>()
            return proxy(SharedPreferences.Editor::class.java) { self, method, args -> when {
                method.startsWith("put") -> { pending[args[0] as String] = args[1]; self }
                method == "remove" -> { pending[args[0] as String] = null; self }
                method == "commit" -> { pending.forEach { (k,v) -> if (v == null) values.remove(k) else values[k] = v }; commits++; true }
                else -> null
            } }
        }
        private val raw = proxy(SharedPreferences::class.java) { _, method, args -> when(method) {
            "getString" -> values[args[0]] ?: args[1]
            "getAll" -> values.toMap()
            "edit" -> editor()
            "contains" -> values.containsKey(args[0])
            else -> null
        } }
        private val cipher = object : PreferenceCipher {
            override fun encrypt(value: String, purpose: String): String {
                check(!(failPayloadEncryption && purpose.contains("__idrug_payload_v1__")))
                return java.util.Base64.getEncoder().encodeToString(value.toByteArray())
            }
            override fun decrypt(value: String, purpose: String) = String(java.util.Base64.getDecoder().decode(value))
        }
        val storage = ProfileSnapshotStorage(EncryptedStringPreferences(raw, "index", cipher), Json)
    }

    private fun record(endpoint: String): StoredProfileMetadata {
        val profile = ProxyConfiguration.fromUrl("vless://73c05d91-fdaf-4676-a285-d1659dfed146@$endpoint:443?security=tls&sni=example.com#Test")
        return StoredProfileMetadata("Test", subscription = SubscriptionMetadata("https://example.com/sub", "Test"),
            payload = StoredProfilePayload(listOf(profile), profile.id.toString()))
    }

    @Test fun metadataAndPayloadPublishInOneCommitAndMetadataStaysSmall() {
        val f = Fixture()
        val next = record("192.0.2.1")
        f.storage.publish("sub", next)
        assertEquals(1, f.commits)
        assertNotNull(f.storage.metadata("sub")!!.revision)
        assertNull(f.storage.metadata("sub")!!.payload)
        assertEquals(next.payload, f.storage.payload("sub"))
    }

    @Test fun encryptionFailureBeforeCommitRetainsBothPreviousValues() {
        val f = Fixture()
        f.storage.publish("sub", record("192.0.2.1"))
        val before = f.values.toMap()
        f.failPayloadEncryption = true
        assertThrows(IllegalStateException::class.java) { f.storage.publish("sub", record("192.0.2.2")) }
        assertEquals(before, f.values)
        assertEquals(1, f.commits)
    }

    @Test fun referenceMigrationJournalPublishesWithPayloadAndSurvivesMetadataOnlyUpdates() {
        val f = Fixture()
        val next = record("192.0.2.1").let { it.copy(identityReferencesPending = true,
            payload = it.payload!!.copy(migratedIds = mapOf("old" to listOf("new")))) }
        f.storage.publish("sub", next)
        assertTrue(f.storage.metadata("sub")!!.identityReferencesPending)
        assertEquals(mapOf("old" to listOf("new")), f.storage.payload("sub")!!.migratedIds)
        f.storage.publish("sub", f.storage.metadata("sub")!!.copy(title = "Renamed"))
        assertTrue(f.storage.metadata("sub")!!.identityReferencesPending)
        assertEquals(next.payload, f.storage.payload("sub"))
        f.storage.publish("sub", f.storage.metadata("sub")!!.copy(identityReferencesPending = false))
        assertFalse(f.storage.metadata("sub")!!.identityReferencesPending)
        assertEquals(next.payload, f.storage.payload("sub"))
    }

    @Test fun staleRefreshCannotResurrectDeletedOrOverwriteNewerRecord() {
        val f = Fixture()
        f.storage.publish("sub", record("192.0.2.1"))
        val captured = f.storage.metadata("sub")!!.revision!!
        f.storage.publish("sub", record("192.0.2.2"))
        val latest = f.values.toMap()
        assertThrows(IllegalStateException::class.java) { f.storage.publish("sub", record("192.0.2.3"), captured) }
        assertEquals(latest, f.values)
        f.values.remove("sub")
        f.values.remove(ProfileSnapshotStorage.payloadKey("sub"))
        assertThrows(IllegalStateException::class.java) { f.storage.publish("sub", record("192.0.2.3"), captured) }
        assertTrue(f.values.isEmpty())
    }
}
