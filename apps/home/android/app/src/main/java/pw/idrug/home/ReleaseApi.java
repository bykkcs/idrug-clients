package pw.idrug.home;

import android.content.Context;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import javax.net.ssl.HttpsURLConnection;

/** The signed Android build pins an immutable manifest. Never follow URLs supplied by a server. */
final class ReleaseApi {
    static final String VERSION = "0.18.0";
    static final String BOARD = "cudy,wr3000s-v1";
    static final String FIRMWARE = "openwrt-25.12.7-mediatek-filogic-cudy_wr3000s-v1-squashfs-sysupgrade.bin";
    private static final String BASE = "https://idrug.pw/assets/idrug-home/" + VERSION + "/";
    private static final String INVALID = "Не удалось проверить файлы iDrug Home. Установка остановлена.";
    private final Source source;
    private final JSONObject artifacts;

    interface Source { byte[] read(String file, int maximum) throws IOException; }

    static ReleaseApi open(Context app) throws IOException {
        try (InputStream input = app.getAssets().open("release.pin")) {
            return new ReleaseApi(new String(bounded(input, 65), StandardCharsets.US_ASCII).trim(),
                    ReleaseApi::get);
        }
    }

    ReleaseApi(String pin, Source source) throws IOException {
        this.source = source;
        byte[] manifest = source.read("manifest.json", 16384);
        if (!sha(manifest).equals(pin)) throw new IOException(INVALID);
        try {
            JSONObject data = new JSONObject(new String(manifest, StandardCharsets.UTF_8));
            if (data.getInt("schema") != 1 || !VERSION.equals(data.getString("version"))
                    || !BOARD.equals(data.getString("board"))
                    || !"aarch64_cortex-a53".equals(data.getString("arch"))) throw new IOException(INVALID);
            artifacts = data.getJSONObject("artifacts");
        } catch (JSONException e) { throw new IOException(INVALID); }
    }

    byte[] firmware(String board) throws IOException {
        if (!BOARD.equals(board)) throw new IOException("Для этой разметки нет проверенного образа.");
        return artifact("firmware", FIRMWARE, 16 << 20);
    }

    record Packages(byte[] pkg, byte[] key) {}
    Packages packages(String board, String manager) throws IOException {
        // Both WR3000S layouts share the same architecture and packages. Never share sysupgrade images.
        if (!BOARD.equals(board) && !(BOARD + "-ubootmod").equals(board)) throw new IOException(INVALID);
        return switch (manager) {
            case "apk" -> new Packages(artifact("apk","home.apk",6 << 20), artifact("pem","idrug-home.pem",8192));
            case "opkg" -> new Packages(artifact("ipk","home.ipk",6 << 20), new byte[0]);
            default -> throw new IOException(INVALID);
        };
    }

    private byte[] artifact(String type, String file, int maximum) throws IOException {
        try {
            JSONObject item = artifacts.getJSONObject(type);
            long expected = item.getLong("size");
            if (expected <= 0 || expected > maximum || !file.equals(item.getString("file"))) throw new IOException(INVALID);
            byte[] data = source.read(file, (int)expected);
            if (data.length != expected || !sha(data).equals(item.getString("sha256"))) throw new IOException(INVALID);
            return data;
        } catch (JSONException e) { throw new IOException(INVALID); }
    }

    static String sha(byte[] data) {
        try {
            byte[] digest = MessageDigest.getInstance("SHA-256").digest(data);
            StringBuilder hex = new StringBuilder(64);
            for (byte b : digest) hex.append(Integer.toHexString((b & 255) + 256).substring(1));
            return hex.toString();
        } catch (NoSuchAlgorithmException e) { throw new IllegalStateException(e); }
    }

    private static byte[] get(String file, int maximum) throws IOException {
        String base = FIRMWARE.equals(file)
                ? "https://downloads.openwrt.org/releases/25.12.7/targets/mediatek/filogic/" : BASE;
        HttpsURLConnection http = (HttpsURLConnection) new URL(base + file).openConnection();
        try {
            http.setUseCaches(false);
            http.setInstanceFollowRedirects(false);
            http.setConnectTimeout(10000);
            http.setReadTimeout(20000);
            http.setRequestProperty("Accept-Encoding", "identity");
            if (http.getResponseCode() != 200 || http.getContentLengthLong() > maximum)
                throw new IOException(INVALID);
            try (InputStream input = http.getInputStream()) { return bounded(input, maximum); }
        } catch (IOException e) {
            if (INVALID.equals(e.getMessage())) throw e;
            throw new IOException("Не удалось скачать файлы с idrug.pw. Проверьте интернет и повторите.");
        } finally { http.disconnect(); }
    }

    static byte[] bounded(InputStream stream, int maximum) throws IOException {
        ByteArrayOutputStream out = new ByteArrayOutputStream(Math.min(maximum,16384));
        byte[] buffer = new byte[16384];
        for (int n; (n = stream.read(buffer)) != -1;) {
            if (out.size() + n > maximum) throw new IOException(INVALID);
            out.write(buffer,0,n);
        }
        if (out.size()==0) throw new IOException(INVALID);
        return out.toByteArray();
    }
}
