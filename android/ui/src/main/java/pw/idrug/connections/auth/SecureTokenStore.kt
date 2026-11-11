package pw.idrug.connections.auth

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import java.util.UUID
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

enum class SecureTokenPurpose { BACKEND_SESSION, SUPPORT_GUEST }

/** Stores a purpose-scoped bearer token with a non-exportable Android Keystore key. */
class SecureTokenStore(
    context: Context,
    private val purpose: SecureTokenPurpose = SecureTokenPurpose.BACKEND_SESSION,
) {
    private val preferences = context.applicationContext
        .getSharedPreferences(
            if (purpose == SecureTokenPurpose.BACKEND_SESSION) AUTH_PREFERENCES else GUEST_PREFERENCES,
            Context.MODE_PRIVATE,
        )

    fun hasToken(): Boolean =
        !preferences.getString(KEY_ENCRYPTED_TOKEN, null).isNullOrBlank() ||
            !preferences.getString(KEY_LEGACY_TOKEN, null).isNullOrBlank()

    private val sessionLock get() = locks.getValue(purpose)

    fun get(): String? = snapshot()?.token

    /** Credential and generation are authenticated/encrypted in the same atomic preference value. */
    fun snapshot(): AccountSession? = synchronized(sessionLock) {
        preferences.getString(KEY_ENCRYPTED_TOKEN, null)?.let { encoded ->
            cache[purpose]?.takeIf { it.encoded == encoded }?.let { return@synchronized it.session }
            val plain = decrypt(encoded)?.takeIf(String::isNotBlank)
                ?: error("Не удалось прочитать защищённую сессию. Повторите попытку.")
            val session = if (plain.startsWith("{")) {
                sessionJson.decodeFromString<AccountSession>(plain)
            } else {
                // Older builds encrypted only the bearer. Upgrade without changing the credential.
                AccountSession(plain, UUID.randomUUID().toString()).also {
                    check(save(it)) { "Не удалось безопасно сохранить сессию" }
                }
            }
            cache[purpose] = CachedToken(preferences.getString(KEY_ENCRYPTED_TOKEN, null)!!, session)
            return@synchronized session
        }
        val legacy = preferences.getString(KEY_LEGACY_TOKEN, null)
            ?.takeIf { purpose == SecureTokenPurpose.BACKEND_SESSION && it.isNotBlank() }
            ?: return@synchronized null
        AccountSession(legacy, UUID.randomUUID().toString()).takeIf { save(it) }
    }

    /** Explicit login establishes a fresh generation, even for the same account. */
    fun set(token: String, principalId: String? = null): Boolean = synchronized(sessionLock) {
        if (token.isBlank()) {
            clearToken()
            return@synchronized false
        }
        save(AccountSession(token, UUID.randomUUID().toString(), principalId))
    }

    /** Compare-and-set prevents a refresh started before logout/login from replacing that session. */
    fun renew(expected: AccountSession, token: String, principalId: String?,
              verifiedLegacyContinuity: Boolean = false): Boolean = synchronized(sessionLock) {
        require(token.isNotBlank())
        val updated = renewedAccountSession(snapshot(), expected, token, principalId, verifiedLegacyContinuity) {
            UUID.randomUUID().toString()
        } ?: return@synchronized false
        check(save(updated)) { "Не удалось безопасно сохранить сессию" }
        true
    }

    private fun save(session: AccountSession): Boolean {
        val encrypted = runCatching { encrypt(sessionJson.encodeToString(session)) }.getOrNull() ?: return false
        val saved = preferences.edit().putString(KEY_ENCRYPTED_TOKEN, encrypted)
            .remove(KEY_LEGACY_TOKEN).commit()
        if (saved) cache[purpose] = CachedToken(encrypted, session)
        return saved
    }

    fun clearToken() = synchronized(sessionLock) {
        cache.remove(purpose)
        check(preferences.edit().remove(KEY_ENCRYPTED_TOKEN).remove(KEY_LEGACY_TOKEN).commit())
    }

    fun clearAll() = synchronized(sessionLock) {
        cache.remove(purpose)
        check(preferences.edit().clear().commit())
    }

    /** UI guards do not invoke Keystore; a cold/mismatched cache fails closed. */
    fun matchesCached(token: String?): Boolean = synchronized(sessionLock) {
        val current = cache[purpose] ?: return@synchronized false
        token != null && current.session.token == token &&
            current.encoded == preferences.getString(KEY_ENCRYPTED_TOKEN, null)
    }

    fun matchesSession(expected: AccountSession?): Boolean = synchronized(sessionLock) {
        val current = cache[purpose] ?: return@synchronized false
        expected != null && sameAccountSession(expected, current.session) &&
            current.encoded == preferences.getString(KEY_ENCRYPTED_TOKEN, null)
    }

    private fun encrypt(token: String): String {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, getOrCreateKey())
        cipher.updateAAD(aad())
        val ciphertext = cipher.doFinal(token.toByteArray(Charsets.UTF_8))
        val payload = ByteArray(cipher.iv.size + ciphertext.size)
        cipher.iv.copyInto(payload)
        ciphertext.copyInto(payload, cipher.iv.size)
        return Base64.encodeToString(payload, Base64.NO_WRAP)
    }

    private fun decrypt(encoded: String): String? = runCatching {
        val payload = Base64.decode(encoded, Base64.NO_WRAP)
        require(payload.size > IV_SIZE_BYTES)
        val iv = payload.copyOfRange(0, IV_SIZE_BYTES)
        val ciphertext = payload.copyOfRange(IV_SIZE_BYTES, payload.size)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, getOrCreateKey(), GCMParameterSpec(TAG_SIZE_BITS, iv))
        cipher.updateAAD(aad())
        String(cipher.doFinal(ciphertext), Charsets.UTF_8)
    }.getOrNull()

    private fun getOrCreateKey(): SecretKey {
        val alias = keyAlias()
        val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }
        (keyStore.getKey(alias, null) as? SecretKey)?.let { return it }
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE).run {
            init(
                KeyGenParameterSpec.Builder(
                    alias,
                    KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT
                )
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build()
            )
            generateKey()
        }
    }

    private fun keyAlias(): String =
        if (purpose == SecureTokenPurpose.BACKEND_SESSION) KEY_ALIAS else GUEST_KEY_ALIAS

    private fun aad(): ByteArray =
        if (purpose == SecureTokenPurpose.BACKEND_SESSION) AUTH_AAD else GUEST_AAD

    private companion object {
        data class CachedToken(val encoded: String, val session: AccountSession)
        val sessionJson = Json { ignoreUnknownKeys = true }
        val locks = SecureTokenPurpose.entries.associateWith { Any() }
        val cache = java.util.concurrent.ConcurrentHashMap<SecureTokenPurpose, CachedToken>()
        const val AUTH_PREFERENCES = "auth"
        const val GUEST_PREFERENCES = "support_guest_secure"
        const val KEY_LEGACY_TOKEN = "token"
        const val KEY_ENCRYPTED_TOKEN = "token_encrypted_v1"
        const val ANDROID_KEYSTORE = "AndroidKeyStore"
        const val KEY_ALIAS = "pw.idrug.connections.backend_session.v1"
        const val GUEST_KEY_ALIAS = "pw.idrug.connections.support_guest.v1"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val IV_SIZE_BYTES = 12
        const val TAG_SIZE_BITS = 128
        val AUTH_AAD = "pw.idrug.connections.auth.jwt.v1".toByteArray(Charsets.UTF_8)
        val GUEST_AAD = "pw.idrug.connections.support.guest.v1".toByteArray(Charsets.UTF_8)
    }
}
