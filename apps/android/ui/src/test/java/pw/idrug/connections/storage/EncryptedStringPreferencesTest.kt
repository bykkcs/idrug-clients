package pw.idrug.connections.storage

import android.content.SharedPreferences
import java.lang.reflect.Proxy
import org.junit.Assert.*
import org.junit.Test

class EncryptedStringPreferencesTest {
    private class Fixture {
        val values = mutableMapOf<String, Any?>()
        var failCipher = false
        var commits = 0
        val cipher = object : PreferenceCipher {
            override fun encrypt(value: String, purpose: String): String {
                check(!failCipher)
                return java.util.Base64.getEncoder().encodeToString("$purpose\u0000$value".toByteArray())
            }
            override fun decrypt(value: String, purpose: String): String {
                val plain = String(java.util.Base64.getDecoder().decode(value))
                require(plain.startsWith("$purpose\u0000"))
                return plain.substringAfter('\u0000')
            }
        }
        @Suppress("UNCHECKED_CAST")
        fun <T> proxy(type: Class<T>, handler: (Any, String, Array<out Any?>) -> Any?): T =
            Proxy.newProxyInstance(type.classLoader, arrayOf(type)) { self, method, args ->
                handler(self, method.name, args ?: emptyArray())
            } as T
        fun editor(): SharedPreferences.Editor {
            val pending = mutableMapOf<String, Any?>()
            var clear = false
            return proxy(SharedPreferences.Editor::class.java) { self, name, args -> when {
                name.startsWith("put") -> { pending[args[0] as String] = args[1]; self }
                name == "remove" -> { pending[args[0] as String] = null; self }
                name == "clear" -> { clear = true; self }
                name == "commit" || name == "apply" -> {
                    if (clear) values.clear()
                    pending.forEach { (key, value) -> if (value == null) values.remove(key) else values[key] = value }
                    commits++; if (name == "commit") true else null
                }
                else -> null
            } }
        }
        val raw = proxy(SharedPreferences::class.java) { _, name, args -> when(name) {
            "getAll" -> values.toMutableMap()
            "getString", "getBoolean" -> values[args[0]] ?: args[1]
            "contains" -> values.containsKey(args[0])
            "edit" -> editor()
            else -> null
        } }
        fun secure(namespace: String = "profiles") = EncryptedStringPreferences(raw, namespace, cipher)
    }
    @Test fun `legacy profiles migrate without losing values or non-string flags`() {
        val fixture = Fixture()
        fixture.values.putAll(mapOf("profile" to "secret", "migrated" to true))
        val prefs = fixture.secure()
        assertEquals("secret", prefs.getString("profile", null))
        prefs.migrateLegacyStrings()
        assertFalse(fixture.values["profile"] == "secret")
        assertEquals("secret", prefs.getString("profile", null))
        assertTrue(prefs.getBoolean("migrated", false))
        prefs.migrateLegacyStrings()
        assertEquals(1, fixture.commits)
    }
    @Test fun `migration encryption failure leaves original payload intact`() {
        val fixture = Fixture()
        fixture.values["profile"] = "recoverable"
        fixture.failCipher = true
        assertThrows(IllegalStateException::class.java) { fixture.secure().migrateLegacyStrings() }
        assertEquals("recoverable", fixture.values["profile"])
        assertEquals(0, fixture.commits)
    }
    @Test fun `mixed editor chaining cannot bypass encryption`() {
        val fixture = Fixture()
        val prefs = fixture.secure()
        assertTrue(prefs.edit().putBoolean("flag", true).putString("profile", "private-key").commit())
        assertFalse(fixture.values["profile"] == "private-key")
        assertEquals("private-key", prefs.getString("profile", null))
        prefs.edit().remove("profile").commit()
        assertFalse(prefs.contains("profile"))
    }
    @Test fun `purpose binds ciphertext to namespace and key and corruption is not erased`() {
        val fixture = Fixture()
        fixture.secure().edit().putString("one", "secret").commit()
        val original = fixture.values.getValue("one")
        fixture.values["two"] = original
        assertThrows(IllegalArgumentException::class.java) { fixture.secure().getString("two", null) }
        assertThrows(IllegalArgumentException::class.java) { fixture.secure("other").getString("one", null) }
        assertEquals(original, fixture.values["one"])
    }
}
