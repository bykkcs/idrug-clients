package pw.idrug.home;

import android.content.Context;
import android.content.SharedPreferences;
import android.security.keystore.KeyGenParameterSpec;
import android.security.keystore.KeyProperties;

import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.Key;
import java.security.KeyStore;
import java.security.MessageDigest;
import java.security.ProviderException;
import java.security.SecureRandom;
import java.util.Arrays;
import java.util.Base64;
import java.util.HashSet;
import java.util.Set;

import javax.crypto.Cipher;
import javax.crypto.KeyGenerator;
import javax.crypto.SecretKey;
import javax.crypto.spec.GCMParameterSpec;

/** Synchronous, app-private owner credentials. Call on the installer worker thread. */
public final class OwnerStore {
    private static final String STORE = "AndroidKeyStore";
    private static final String ALIAS = "pw.idrug.home.owner.v1";
    private static final String BASE32 = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567";
    private static final int IV_BYTES = 12;
    private static final int TAG_BITS = 128;
    // Two activities may have different OwnerStore instances during installation.
    private static final Object LOCK = new Object();
    private static final Set<String> pending = new HashSet<>();
    private final SharedPreferences prefs;

    public OwnerStore(Context context) {
        prefs = context.getSharedPreferences("owners-v1", Context.MODE_PRIVATE);
    }

    /** Persist the key before returning the verifier to the installer, including on retries. */
    public String prepare(String sshFingerprint) {
        return access(sshFingerprint, true);
    }

    public String reveal(String sshFingerprint) {
        return access(sshFingerprint, false);
    }

    private String access(String fingerprint, boolean installing) {
        String id = ownerId(fingerprint);
        synchronized (LOCK) {
            String saved = prefs.getString(id, null);
            if (saved == null && !installing) return null;
            byte[] raw = null;
            try {
                SecretKey key = wrappingKey();
                if (saved == null) {
                    if (host(fingerprint) != null || tls(fingerprint) != null || fingerprint.equals(latest())) {
                        throw new IllegalStateException("Нет ключа ранее установленного роутера.");
                    }
                    raw = generate();
                } else {
                    raw = open(key, fingerprint, saved);
                }
                // A failed commit can still update the in-memory preferences.
                // Retry the same key with a fresh IV before releasing its verifier.
                if (installing && (saved == null || pending.contains(id))) {
                    pending.add(id);
                    commit(prefs.edit().putString(id, seal(key, fingerprint, raw)));
                    pending.remove(id);
                }
                return installing ? digest(raw) : format(raw);
            } catch (GeneralSecurityException | IOException | ProviderException | IllegalArgumentException e) {
                throw new IllegalStateException("Не удалось открыть хранилище ключей роутера.", e);
            } finally {
                if (raw != null) Arrays.fill(raw, (byte) 0);
            }
        }
    }

    public void finish(String sshFingerprint, String host, String tlsHex) {
        finish(sshFingerprint,host,tlsHex,null,false);
    }

    /** Board and image status are saved atomically with the key association, never a user's guess. */
    public void finish(String sshFingerprint, String host, String tlsHex, String board, boolean image) {
        RouterCatalog.Profile p=RouterCatalog.find(board);
        if ((board!=null && p==null) || (image && (p==null || !p.lab)) || (!image && p!=null && !p.legacyPackage))
            throw new IllegalArgumentException("Неизвестный профиль роутера.");
        String id = ownerId(sshFingerprint);
        if (host == null || !host.matches("[a-zA-Z0-9._:\\[\\]%-]+")) {
            throw new IllegalArgumentException("Некорректный адрес роутера.");
        }
        if (tlsHex == null || !tlsHex.matches("[a-fA-F0-9]{64}")) {
            throw new IllegalArgumentException("Некорректный отпечаток сертификата роутера.");
        }
        synchronized (LOCK) {
            if (!prefs.contains(id) || pending.contains(id)) {
                throw new IllegalStateException("Сначала сохраните ключ роутера.");
            }
            String old=board(sshFingerprint);
            if(old!=null && board!=null && !old.equals(board))
                throw new IllegalStateException("Идентификатор платы изменился. Проверьте прежнюю привязку.");
            if(isImage(sshFingerprint) && !image)
                throw new IllegalStateException("Лабораторную привязку нельзя заменить пакетной.");
            SharedPreferences.Editor edit=prefs.edit().putString("host." + id, host).putString("tls." + id, tlsHex)
                    .putString("latest", sshFingerprint);
            if(board!=null) edit.putString("board."+id,board);
            edit.putBoolean("image."+id,image);
            commit(edit);
        }
    }

    public String latest() {
        return prefs.getString("latest", null);
    }

    public String host(String sshFingerprint) {
        return prefs.getString("host." + ownerId(sshFingerprint), null);
    }

    public String tls(String sshFingerprint) {
        return prefs.getString("tls." + ownerId(sshFingerprint), null);
    }

    public String board(String fingerprint) {
        return fingerprint==null?null:prefs.getString("board."+ownerId(fingerprint),null);
    }

    public boolean isImage(String fingerprint) {
        return fingerprint!=null && prefs.getBoolean("image."+ownerId(fingerprint),false);
    }

    public boolean canOpen(String fingerprint,boolean bench) {
        if(fingerprint==null)return false;
        String id=board(fingerprint);
        RouterCatalog.Profile p=RouterCatalog.find(id);
        if(isImage(fingerprint)) return bench && p!=null && p.lab;
        // Pre-catalog owner records were created only for the original Cudy package.
        return id==null || (p!=null && p.legacyPackage);
    }

    private static String ownerId(String fingerprint) {
        if (fingerprint == null || fingerprint.trim().isEmpty()) {
            throw new IllegalArgumentException("Отсутствует отпечаток SSH.");
        }
        return "key." + fingerprint;
    }

    private static void commit(SharedPreferences.Editor editor) {
        if (!editor.commit()) throw new IllegalStateException("Не удалось сохранить данные роутера.");
    }

    private SecretKey wrappingKey() throws GeneralSecurityException, IOException {
        KeyStore store = KeyStore.getInstance(STORE);
        store.load(null);
        Key key = store.getKey(ALIAS, null);
        if (key instanceof SecretKey) return (SecretKey) key;
        if (store.containsAlias(ALIAS) || !prefs.getAll().isEmpty()) {
            throw new IllegalStateException("Сохранённые ключи недоступны на этом устройстве.");
        }
        KeyGenerator generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, STORE);
        generator.init(new KeyGenParameterSpec.Builder(ALIAS,
                KeyProperties.PURPOSE_ENCRYPT | KeyProperties.PURPOSE_DECRYPT)
                .setKeySize(256)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .build());
        return generator.generateKey();
    }

    static String seal(SecretKey key, String fingerprint, byte[] raw) throws GeneralSecurityException {
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.ENCRYPT_MODE, key);
        cipher.updateAAD(fingerprint.getBytes(StandardCharsets.UTF_8));
        byte[] iv = cipher.getIV();
        if (iv.length != IV_BYTES) throw new GeneralSecurityException("Unexpected GCM IV length");
        byte[] sealed = cipher.doFinal(raw);
        return Base64.getEncoder().encodeToString(ByteBuffer.allocate(iv.length + sealed.length)
                .put(iv).put(sealed).array());
    }

    static byte[] open(SecretKey key, String fingerprint, String saved) throws GeneralSecurityException {
        byte[] blob = Base64.getDecoder().decode(saved);
        if (blob.length != IV_BYTES + 32 + TAG_BITS / 8) throw new GeneralSecurityException("Invalid entry");
        Cipher cipher = Cipher.getInstance("AES/GCM/NoPadding");
        cipher.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(TAG_BITS, blob, 0, IV_BYTES));
        cipher.updateAAD(fingerprint.getBytes(StandardCharsets.UTF_8));
        return cipher.doFinal(blob, IV_BYTES, blob.length - IV_BYTES);
    }

    static byte[] generate() {
        // 32 independent, uniformly distributed base32 digits give 160 bits.
        byte[] raw = new byte[32];
        new SecureRandom().nextBytes(raw);
        for (int i = 0; i < raw.length; i++) raw[i] = (byte) BASE32.charAt(raw[i] & 31);
        return raw;
    }

    static String digest(byte[] raw) throws GeneralSecurityException {
        StringBuilder hex = new StringBuilder(64);
        for (byte b : MessageDigest.getInstance("SHA-256").digest(raw)) {
            hex.append(Character.forDigit((b & 255) >>> 4, 16)).append(Character.forDigit(b & 15, 16));
        }
        return hex.toString();
    }

    static String format(byte[] raw) {
        StringBuilder code = new StringBuilder(35);
        for (int i = 0; i < raw.length; i++) {
            if (i > 0 && i % 8 == 0) code.append('-');
            code.append((char) raw[i]);
        }
        return code.toString();
    }
}
