package pw.idrug.home;

import android.content.Context;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;

import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.KeyStore;
import java.util.Arrays;
import java.util.Base64;
import java.util.regex.Pattern;
import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/** Account access is independent of every router owner key. No credentials in
 * saved UI state, browser intents, panel messages or device backups. */
final class AccountSession {
    private AccountSession() {}
    private static final String STORE = "AndroidKeyStore";
    private static final String ALIAS = "pw.idrug.home.account.v1";
    private static final Pattern JWT = Pattern.compile("[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+");
    private static String active;
    private static long generation;

    private static SharedPreferences prefs(Context context) {
        return context.getSharedPreferences("account-v1", Context.MODE_PRIVATE);
    }

    static boolean valid(String value) {
        return value != null && value.length() <= 16384 && JWT.matcher(value).matches();
    }

    static synchronized long generation() { return generation; }
    static synchronized String current() { return active; }
    static synchronized boolean saved(Context context) {
        return prefs(context).contains("sealed") && HomeLock.enabled(context);
    }

    static synchronized String restore(Context context) {
        if (!prefs(context).contains("sealed")) return active;
        if (!HomeLock.enabled(context)) { clear(context); return null; }
        if (active != null) return active;
        try {
            active = unseal(key(false), prefs(context).getString("sealed",""));
        } catch (Exception unavailable) {
            clear(context);
        }
        return active;
    }

    // Only the most recent session may commit after a slow /me response.
    static synchronized boolean store(Context context, String jwt, boolean remember, long expected) {
        if (expected != generation || !valid(jwt)) return false;
        if (!remember || !HomeLock.enabled(context)) {
            if (prefs(context).contains("sealed")) erase(context);
            active = jwt;
            return !remember;
        }
        try {
            String sealed = seal(key(true), jwt);
            if (!prefs(context).edit().putString("sealed", sealed).commit()) throw new IllegalStateException();
            active = jwt;
            return true;
        } catch (Exception unavailable) {
            erase(context);
            active = jwt;
            return false;
        }
    }

    static synchronized void clear(Context context) {
        generation++;
        active = null;
        erase(context);
    }

    private static void erase(Context context) {
        prefs(context).edit().clear().commit();
        try {
            KeyStore store = KeyStore.getInstance(STORE);
            store.load(null);
            store.deleteEntry(ALIAS);
        } catch (Exception unavailable) {
            // The encrypted value was removed even if Keystore was reset.
        }
    }

    private static SecretKey key(boolean create) throws Exception {
        KeyStore store = KeyStore.getInstance(STORE);
        store.load(null);
        if (store.getKey(ALIAS, null) instanceof SecretKey existing) return existing;
        if (!create) throw new GeneralSecurityException();
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, STORE);
        generator.init(new KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE).build());
        return generator.generateKey();
    }

    static String seal(SecretKey key, String token) throws GeneralSecurityException {
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE, key);
        cipher.updateAAD(ALIAS.getBytes(StandardCharsets.US_ASCII));
        byte[] iv = cipher.getIV();
        if (iv.length != 12 || !valid(token)) throw new GeneralSecurityException();
        byte[] plain = token.getBytes(StandardCharsets.US_ASCII);
        try {
            byte[] data = cipher.doFinal(plain);
            return Base64.getEncoder().encodeToString(ByteBuffer.allocate(iv.length+data.length).put(iv).put(data).array());
        } finally { Arrays.fill(plain,(byte)0); }
    }

    static String unseal(SecretKey key, String encoded) throws GeneralSecurityException {
        if (encoded.length() > 22000) throw new GeneralSecurityException();
        byte[] data = Base64.getDecoder().decode(encoded);
        if (data.length < 29) throw new GeneralSecurityException();
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(128,data,0,12));
        cipher.updateAAD(ALIAS.getBytes(StandardCharsets.US_ASCII));
        byte[] plain = cipher.doFinal(data,12,data.length-12);
        try {
            String jwt = new String(plain,StandardCharsets.US_ASCII);
            if (!valid(jwt)) throw new GeneralSecurityException();
            return jwt;
        } finally { Arrays.fill(plain,(byte)0); }
    }
}
