package pw.idrug.home;

import android.content.Intent;
import org.json.JSONObject;
import java.io.IOException;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Base64;
import javax.net.ssl.HttpsURLConnection;

/** One authenticated gateway, one stable slot across phones. */
final class RouterBinding {
    private final String hardware, model, release;

    static Intent attach(Intent target, String fingerprint, JSONObject state) {
        return target.putExtra("hardware", identifier(fingerprint))
                .putExtra("model", state.optString("model"))
                .putExtra("release", state.optString("release"));
    }

    private static String identifier(String fingerprint) {
        // Domain separation: the SSH key fingerprint itself never leaves the installer.
        try {
            byte[] identifier = MessageDigest.getInstance("SHA-256").digest(
                    ("idrug-home/router/v1/" + fingerprint).getBytes(StandardCharsets.UTF_8));
            return "home-" + Base64.getUrlEncoder().withoutPadding().encodeToString(identifier);
        } catch (NoSuchAlgorithmException impossible) {
            throw new IllegalStateException(impossible);
        }
    }

    static RouterBinding from(Intent intent) throws IOException {
        String hardware = intent.getStringExtra("hardware");
        String fingerprint = intent.getStringExtra("router");
        if (hardware == null || !hardware.matches("home-[A-Za-z0-9_-]{43}")
                || (fingerprint != null && !hardware.equals(identifier(fingerprint)))) {
            throw new IOException("Откройте роутер заново.");
        }
        return new RouterBinding(hardware, intent.getStringExtra("model"), intent.getStringExtra("release"));
    }

    private RouterBinding(String id, String model, String release) {
        hardware = id;
        this.model = clean(model, "Cudy WR3000S", 64);
        this.release = clean(release, "OpenWrt", 40);
    }

    private static String clean(String value, String fallback, int max) {
        String ascii = value == null ? "" : value.replaceAll("[^A-Za-z0-9 ._+-]", " ").trim();
        return ascii.isEmpty() ? fallback : ascii.substring(0, Math.min(max, ascii.length()));
    }

    String model() { return model; }
    String slotName() { return model + " / Home " + hardware.substring(5, 17); }

    boolean matches(JSONObject device) {
        return "active".equals(device.optString("state")) && sameRouter(device);
    }

    boolean sameRouter(JSONObject device) {
        return "OpenWrt".equals(device.optString("os"))
                && device.optString("model").endsWith(" / Home " + hardware.substring(5, 17));
    }

    static boolean allowed(String value) {
        if (value == null || value.length() > 2048) return false;
        try {
            URI uri = URI.create(value);
            if (!"https".equals(uri.getScheme()) || !"idrug.pw".equals(uri.getRawAuthority())
                    || uri.getRawFragment() != null) return false;
            String query = uri.getRawQuery();
            if (uri.getRawPath().matches("/sub/[.]{1,2}")) return false;
            return (uri.getRawPath().matches("/sub/[A-Za-z0-9._~-]+") && query == null)
                    || (uri.getRawPath().matches("/api/v1/users/[A-Za-z0-9_-]+/sub") && query != null
                    && query.matches("token=[a-zA-Z0-9._~-]+"));
        } catch (IllegalArgumentException ignored) { return false; }
    }

    interface Endpoint {
        HttpsURLConnection open(URI uri) throws IOException;
    }

    static final class DeliveryError extends IOException {
        DeliveryError(String message) { super(message); }
    }

    /** Fetching the standard catalogue also registers this router's X-HWID.
     * Only call after user consent and a successful router capability check. */
    JSONObject connection(String subscriptionUrl) throws IOException {
        return connection(subscriptionUrl, uri -> (HttpsURLConnection) uri.toURL().openConnection());
    }

    JSONObject connection(String subscriptionUrl, Endpoint endpoint) throws IOException {
        if (!allowed(subscriptionUrl)) throw new DeliveryError("Проверьте адрес подписки в личном кабинете.");
        try {
            HttpsURLConnection c = endpoint.open(URI.create(subscriptionUrl));
            try {
                c.setUseCaches(false);
                c.setInstanceFollowRedirects(false);
                c.setConnectTimeout(10000);
                c.setReadTimeout(20000);
                c.setRequestProperty("User-Agent", "iDrug-Home/" + BuildConfig.VERSION_NAME);
                c.setRequestProperty("Accept", "text/plain");
                c.setRequestProperty("X-HWID", hardware);
                c.setRequestProperty("X-Device-OS", "OpenWrt");
                c.setRequestProperty("X-Ver-OS", release);
                c.setRequestProperty("X-Device-Model", slotName());
                int status = c.getResponseCode();
                if (status == 403) throw new DeliveryError("Проверьте срок подписки, остаток трафика и лимит устройств.");
                if (status != 200) throw new DeliveryError("Не удалось получить профиль iDrug. Обновите данные.");
                String error = c.getHeaderField("X-iDrug-Error-Code");
                String mime = c.getContentType();
                if ((error != null && !error.isEmpty()) || c.getContentLengthLong() > ConnectionProfile.MAX_BYTES
                        || mime == null || !"text/plain".equalsIgnoreCase(mime.split(";", 2)[0].trim())) {
                    throw new ConnectionProfile.Unsupported();
                }
                try (var input = c.getInputStream()) {
                    return ConnectionProfile.read(input);
                }
            } finally { c.disconnect(); }
        } catch (DeliveryError | ConnectionProfile.Unsupported e) {
            throw e;
        } catch (IOException | RuntimeException e) {
            throw new DeliveryError("Нет ответа от iDrug. Проверьте подключение к интернету.");
        }
    }
}
