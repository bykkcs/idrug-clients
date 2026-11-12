package pw.idrug.connections.storage

import android.content.Context
import android.content.SharedPreferences
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** Encrypts profile payloads and tokenized subscription URLs, including their index copies.
 * Keys/booleans stay unchanged for compatibility. Failure never deletes the old value.
 */
internal class EncryptedStringPreferences(
    private val source: SharedPreferences,
    private val namespace: String,
    private val cipher: PreferenceCipher = KeystorePreferenceCipher,
    private val protectedKeys: Set<String>? = null
) : SharedPreferences by source {
    private val decoded = LinkedHashMap<String, Pair<String, String>>(16, 0.75f, true)
    private var decodedChars = 0
    fun keys(): Set<String> = source.all.keys
    override fun getString(key: String?, defValue: String?): String? {
        val value = source.getString(key, null) ?: return defValue
        return decode(requireNotNull(key), value)
    }

    override fun getAll(): MutableMap<String, *> = source.all.mapValues { (key, value) ->
        if (value is String) decode(key, value) else value
    }.toMutableMap()

    override fun edit(): SharedPreferences.Editor = EncryptedEditor(source.edit())

    /** Only on IO; each replacement is atomic and leaves legacy data on encryption failure. */
    fun migrateLegacyStrings() = synchronized(lock) {
        val editor = source.edit()
        var changed = false
        source.all.forEach { (key, value) ->
            if (value is String && !value.startsWith(PREFIX) && protects(key)) {
                editor.putString(key, encode(key, value))
                changed = true
            }
        }
        if (changed) check(editor.commit()) { "Unable to persist protected profiles" }
    }

    private fun decode(key: String, value: String): String {
        if (!value.startsWith(PREFIX)) return value
        synchronized(decoded) { decoded[key]?.takeIf { it.first == value }?.let { return it.second } }
        val plain = cipher.decrypt(value.removePrefix(PREFIX), "$namespace:$key")
        synchronized(decoded) {
            decoded.remove(key)?.let { decodedChars -= it.second.length }
            // Bound plaintext cache by weight, not profile count; subscriptions can be large.
            if (plain.length <= 512 * 1024) {
                decoded[key] = value to plain
                decodedChars += plain.length
            }
            while (decodedChars > 512 * 1024 || decoded.size > 32) {
                val oldest = decoded.entries.iterator()
                decodedChars -= oldest.next().value.second.length
                oldest.remove()
            }
        }
        return plain
    }
    private fun protects(key: String) = protectedKeys == null || key in protectedKeys
    private fun encode(key: String, value: String) =
        if (protects(key)) PREFIX + cipher.encrypt(value, "$namespace:$key") else value

    private inner class EncryptedEditor(private val delegate: SharedPreferences.Editor) : SharedPreferences.Editor by delegate {
        // Encode before commit/apply: a failure cannot publish an incomplete value.
        override fun putString(key: String?, value: String?): SharedPreferences.Editor {
            delegate.putString(key, value?.let { encode(requireNotNull(key), it) })
            return this
        }
        override fun remove(key: String?): SharedPreferences.Editor { delegate.remove(key); return this }
        override fun clear(): SharedPreferences.Editor { delegate.clear(); return this }
        override fun putBoolean(key: String?, value: Boolean): SharedPreferences.Editor { delegate.putBoolean(key, value); return this }
        override fun putInt(key: String?, value: Int): SharedPreferences.Editor { delegate.putInt(key, value); return this }
        override fun putLong(key: String?, value: Long): SharedPreferences.Editor { delegate.putLong(key, value); return this }
        override fun putFloat(key: String?, value: Float): SharedPreferences.Editor { delegate.putFloat(key, value); return this }
        override fun putStringSet(key: String?, values: MutableSet<String>?): SharedPreferences.Editor =
            error("Profile string sets are not supported")
        override fun commit(): Boolean = synchronized(lock) { delegate.commit() }
        override fun apply() = synchronized(lock) { delegate.apply() }
    }

    companion object {
        private const val PREFIX = "idrug-gcm-v1:"
        private val lock = Any()
        fun open(context: Context, name: String) = EncryptedStringPreferences(
            context.getSharedPreferences(name, Context.MODE_PRIVATE), name
        )
        fun accountUi(context: Context) = EncryptedStringPreferences(
            context.getSharedPreferences("idrug_ui", Context.MODE_PRIVATE), "idrug_ui",
            protectedKeys = setOf("last_account_subscription_url")
        )
    }
}

internal interface PreferenceCipher {
    fun encrypt(value: String, purpose: String): String
    fun decrypt(value: String, purpose: String): String
}

internal object KeystorePreferenceCipher : PreferenceCipher {
    private val key: SecretKey by lazy {
        val alias = "pw.idrug.connections.profile_payloads.v1"
        val store = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (store.getKey(alias, null) as? SecretKey) ?: KeyGenerator.getInstance("AES", "AndroidKeyStore").run {
            init(KeyGenParameterSpec.Builder(alias, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).setKeySize(256).build())
            generateKey()
        }
    }
    override fun encrypt(value: String, purpose: String): String {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key)
        cipher.updateAAD(purpose.toByteArray(Charsets.UTF_8))
        return Base64.encodeToString(cipher.iv + cipher.doFinal(value.toByteArray(Charsets.UTF_8)), Base64.NO_WRAP)
    }
    override fun decrypt(value: String, purpose: String): String {
        val payload = Base64.decode(value, Base64.NO_WRAP)
        require(payload.size >= 28) { "Invalid protected profile" }
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, payload.copyOfRange(0, 12)))
        cipher.updateAAD(purpose.toByteArray(Charsets.UTF_8))
        return cipher.doFinal(payload, 12, payload.size - 12).toString(Charsets.UTF_8)
    }
}
