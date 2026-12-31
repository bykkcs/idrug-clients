package pw.idrug.home;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.URI;
import java.net.URISyntaxException;
import java.net.URL;
import java.net.URLEncoder;
import java.util.HashSet;
import java.util.Set;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.Iterator;
import java.util.List;
import java.util.Locale;

import javax.net.ssl.HttpsURLConnection;

/** Only the first-party account API receives Authorization. No browser cookies or router credentials. */
final class AccountApi {
    static final String SITE = "https://idrug.pw";
    static final String PROFILE = SITE + "/profile";
    private static final String ME = "/api/v1/me";
    private static final String DEVICES = ME + "/devices";
    private static final String PAY = "/api/pay";
    private static final int MAX_BYTES = 1024 * 1024;

    static final class Expired extends IOException {}
    static final class Unavailable extends IOException {
        final int status;
        Unavailable() { this(0); }
        Unavailable(int status) { this.status = status; }
    }
    private static final String SUPPORT = "/api/v1/support";
    interface Transport {
        JSONObject send(String method, String path, String token, String body, boolean guest) throws IOException, JSONException;
    }

    private final Transport transport;
    AccountApi() { this(AccountApi::request); }
    AccountApi(Transport transport) { this.transport = transport; }

    record Offer(int days, int rubles, String label) {}
    static final class Profile {
        final String name, email, status, expires, avatar, telegramId;
        final boolean ready, provisioning, freeAvailable, telegramLinked, googleLinked, free;
        final String telegramLink;
        final int days;
        final List<Offer> offers = new ArrayList<>();
        private final String subscription, refreshed;

        Profile(JSONObject data) throws JSONException {
            JSONObject user = data.getJSONObject("user");
            JSONObject telegram = data.optJSONObject("telegram");
            telegramLinked = telegram != null && telegram.optBoolean("linked");
            String bot = telegram == null ? "" : text(telegram, "bot_url");
            telegramLink = bot.matches("https://t[.]me/[A-Za-z0-9_]{3,64}[?]start=migrate") ? bot : "";
            googleLinked = text(user, "auth_provider").toLowerCase(Locale.ROOT).contains("google");
            Object jwt = data.opt("jwt");
            refreshed = jwt instanceof String value && AccountSession.valid(value) ? value : null;
            email = text(user, "email");
            avatar = text(user, "photo_url").isEmpty() ? text(user, "avatar_url") : text(user, "photo_url");
            telegramId = telegram == null ? "" : telegram.optString("telegram_id", "");
            String title = (text(user, "first_name") + " " + text(user, "last_name")).trim();
            if (title.isEmpty()) title = text(user, "username");
            name = title.isEmpty() ? (email.isEmpty() ? "Аккаунт iDrug" : email) : title;
            JSONObject sub = data.optJSONObject("subscription");
            if (sub == null) sub = new JSONObject();
            status = text(sub, "status");
            expires = text(sub, "expires_at");
            days = Math.max(0, sub.optInt("days_left"));
            provisioning = sub.optBoolean("provisioning");
            ready = status.equals("active") && sub.optBoolean("ready") && !provisioning;
            free = "free_30gb".equals(text(sub, "plan")) || "free_30gb".equals(text(sub,"bundle_name"));
            freeAvailable = !ready && !provisioning && Boolean.TRUE.equals(data.opt("free_plan_available"));
            Object url = sub.opt("subscription_url");
            subscription = ready && !free && url instanceof String link && RouterBinding.allowed(link) ? link : "";
            JSONObject prices = data.optJSONObject("prices");
            JSONObject durations = data.optJSONObject("durations");
            if (prices == null) return;
            for (Iterator<String> it = prices.keys(); it.hasNext();) {
                String key = it.next();
                if (!key.matches("[1-9][0-9]{0,4}")) continue;
                int duration = Integer.parseInt(key), price = prices.optInt(key, 0);
                if (price <= 0 || price != prices.optDouble(key, -1)) continue;
                String label = durations == null ? "" : text(durations, key);
                offers.add(new Offer(duration, price, label.isEmpty() ? key + " дн." : label));
            }
            offers.sort(Comparator.comparingInt(Offer::days));
        }

        // Hand only the subscription URL to RouterBinding; it validates the allowed endpoint.
        String subscriptionUrl() { return subscription; }
        String sessionToken(String previous) { return refreshed == null ? previous : refreshed; }
    }

    static final class Devices {
        final int used, limit, available;
        final boolean personal;
        final List<JSONObject> slots = new ArrayList<>();
        Devices(JSONObject data) throws JSONException {
            personal = "account".equals(data.opt("scope"));
            used = data.getInt("used");
            limit = data.getInt("limit");
            available = data.getInt("available");
            JSONArray rows = data.getJSONArray("devices");
            if (used < 0 || available < 0 || limit < 0 || rows.length() > 512) throw new JSONException("devices");
            Set<String> ids = new HashSet<>();
            for (int i = 0; i < rows.length(); i++) {
                JSONObject row = rows.getJSONObject(i);
                String id = text(row, "id");
                if (!id.isEmpty() && !ids.add(id)) throw new JSONException("device");
                slots.add(row);
            }
        }
    }

    Profile profile(String jwt) throws IOException, JSONException {
        return new Profile(transport.send("GET", ME, jwt, null, false));
    }

    Devices devices(String jwt) throws IOException, JSONException {
        return new Devices(transport.send("GET", DEVICES, jwt, null, false));
    }

    String checkout(String jwt, Offer offer) throws IOException, JSONException {
        return checkout(jwt, offer, null);
    }

    String checkout(String jwt, Offer offer, Quote quote) throws IOException, JSONException {
        String form = "location=vless_bundle&source=android&duration=" + offer.days;
        if (quote != null) {
            if (!quote.offer().equals(offer)) throw new Unavailable();
            form += "&promo_code=" + URLEncoder.encode(quote.code(), "UTF-8");
        }
        JSONObject data = transport.send("POST", PAY, jwt, form, false);
        String url = text(data, "payment_url");
        if (!data.optBoolean("success") || !provider(url)) throw new Unavailable();
        return url;
    }

    record Quote(Offer offer, String code, int rubles, int bonus) {}

    Quote promo(String jwt, Offer offer, String code) throws IOException, JSONException {
        code = code.trim();
        if (code.isEmpty() || code.length() > 64) throw new Unavailable();
        JSONObject body = new JSONObject().put("duration", offer.days).put("code", code);
        JSONObject data = transport.send("POST", "/api/promos/validate", jwt, body.toString(), false);
        JSONObject promo = data.getJSONObject("promo");
        int total = promo.getInt("final_price_rub"), bonus = promo.optInt("bonus_days");
        String accepted = text(promo, "code");
        if (!Boolean.TRUE.equals(data.opt("ok")) || !code.equalsIgnoreCase(accepted)
                || total < 0 || total > offer.rubles || bonus < 0) throw new Unavailable();
        return new Quote(offer, accepted, total, bonus);
    }

    void claimFree(String jwt) throws IOException, JSONException {
        JSONObject data = transport.send("POST", ME + "/free", jwt, "{}", false);
        if (!"free_30gb".equals(text(data, "plan"))) throw new Unavailable();
    }

    // Older single-account registrations may lack a member id. For shared
    // subscriptions insist on explicit ownership in addition to deletion rights.
    static boolean removable(Devices list, JSONObject row) {
        String state = text(row, "state");
        return ("active".equals(state) || "syncing".equals(state))
                && list.slots.contains(row) && Boolean.TRUE.equals(row.opt("can_delete"))
                && (list.personal || Boolean.TRUE.equals(row.opt("is_mine")))
                && row.opt("id") instanceof String id && id.matches("dev_[a-zA-Z0-9_-]{32}");
    }

    // Only 204 or a 202 naming the exact same opaque identifier acknowledges removal.
    boolean unlink(String jwt, Devices list, JSONObject row) throws IOException, JSONException {
        if (!removable(list,row)) throw new Unavailable();
        String id = row.getString("id");
        JSONObject pending = transport.send("DELETE", DEVICES + "/" + id, jwt, null, false);
        if (pending == null) return true;
        if (!id.equals(pending.opt("device_id")) || !"removing".equals(pending.opt("status"))) throw new Unavailable();
        return false;
    }

    JSONObject referrals(String jwt) throws IOException, JSONException {
        JSONObject data = transport.send("GET", "/api/v1/referrals", jwt, null, false);
        if (!text(data, "url").matches("https://idrug[.]pw/r/[A-Za-z0-9]{4,24}/?")
                || data.getInt("referrals_count") < 0 || data.getInt("commission_percent") < 0
                || data.getInt("commission_percent") > 100) throw new Unavailable();
        data.getLong("balance_kopecks");
        data.getLong("earned_kopecks");
        return data;
    }

    static final List<String> TOPICS = java.util.Arrays.asList("connection", "payment", "devices", "account", "other");
    // Guest credentials stay scoped to the guest endpoints and the life of this panel.
    private String guestToken;

    private JSONObject support(String jwt, String endpoint, String body) throws IOException, JSONException {
        if (jwt == null && guestToken == null) {
            JSONObject guest = transport.send("POST", SUPPORT + "/guest-session", null, "{}", true);
            String key = text(guest, "token");
            if (!text(guest, "guest_id").startsWith("guest-") || !key.matches("[!-~]{1,4096}")) throw new Unavailable();
            guestToken = key;
        }
        try {
            return transport.send(body == null ? "GET" : "POST", SUPPORT + endpoint,
                    jwt == null ? guestToken : jwt, body, jwt == null);
        } catch (Expired expired) {
            if (jwt != null) throw expired;
            guestToken = null;
            throw new Unavailable(401);
        }
    }

    JSONObject conversation(String jwt) throws IOException, JSONException {
        Object current = support(jwt, "/conversation", null).get("conversation");
        if (current == JSONObject.NULL) return null;
        if (!(current instanceof JSONObject object)) throw new Unavailable();
        return ticket(object);
    }

    JSONObject tickets(String jwt) throws IOException, JSONException {
        return support(jwt, "/tickets", null);
    }

    JSONObject message(String jwt, String topic, String value) throws IOException, JSONException {
        value = value.trim();
        if (!TOPICS.contains(topic) || value.isEmpty() || value.codePointCount(0, value.length()) > 4000)
            throw new Unavailable();
        JSONObject body = new JSONObject().put("category", topic).put("message", value);
        return ticket(support(jwt, "/messages", body.toString()));
    }

    private static JSONObject ticket(JSONObject data) throws JSONException, Unavailable {
        if (data.getLong("id") <= 0 || !"open".equals(data.opt("status"))) throw new Unavailable();
        JSONArray messages = data.getJSONArray("messages");
        for (int i=0; i<messages.length(); i++) {
            JSONObject row = messages.getJSONObject(i);
            if (row.getLong("id") <= 0 || !(row.opt("body") instanceof String)) throw new Unavailable();
        }
        return data;
    }

    void closeChat(String jwt) throws IOException, JSONException {
        if (!Boolean.TRUE.equals(support(jwt, "/conversation/close", "{}").opt("ok"))) throw new Unavailable();
    }

    // Mirror app/payments/mulen_checkout.py. Compare the authority too, to
    // rule out different interpretations of userinfo and encoded delimiters.
    static boolean provider(String value) {
        try {
            URI uri = new URI(value);
            String host = uri.getHost();
            if (host == null || !"https".equalsIgnoreCase(uri.getScheme()) ||
                    uri.getRawUserInfo() != null || (uri.getPort() != -1 && uri.getPort() != 443) ||
                    !uri.getRawAuthority().equalsIgnoreCase(host + (uri.getPort() == 443 ? ":443" : "")))
                return false;
            host = host.toLowerCase(Locale.ROOT);
            return host.equals("mulenpay.com") || host.endsWith(".mulenpay.com") ||
                    host.equals("mulenpay.ru") || host.endsWith(".mulenpay.ru");
        } catch (URISyntaxException ignored) {
            return false;
        }
    }

    static String text(JSONObject obj, String key) {
        return obj.opt(key) instanceof String value ? value.trim() : "";
    }

    private static JSONObject request(String method, String path, String token, String form, boolean guest) throws IOException, JSONException {
        HttpsURLConnection http = (HttpsURLConnection) new URL(SITE + path).openConnection();
        try {
            http.setInstanceFollowRedirects(false);
            http.setConnectTimeout(12_000);
            http.setReadTimeout(20_000);
            http.setUseCaches(false);
            http.setRequestProperty("Accept", "application/json");
            http.setRequestMethod(method);
            http.setRequestProperty("Cache-Control", "no-store");
            if (path.startsWith(SUPPORT + "/")) {
                http.setRequestProperty("X-iDrug-Client", "android");
                http.setRequestProperty("X-iDrug-Client-Name", "iDrug Home");
                http.setRequestProperty("X-App-Version", BuildConfig.VERSION_NAME);
            } else if (guest) throw new Unavailable();
            if (guest) {
                if (token != null) http.setRequestProperty("X-iDrug-Guest-Token", token);
            } else http.setRequestProperty("Authorization", "Bearer " + token);
            if (form != null) {
                byte[] body = form.getBytes(StandardCharsets.UTF_8);
                http.setDoOutput(true);
                http.setFixedLengthStreamingMode(body.length);
                http.setRequestProperty("Content-Type", PAY.equals(path) ? "application/x-www-form-urlencoded" : "application/json");
                try (var out = http.getOutputStream()) { out.write(body); }
            }
            int code = http.getResponseCode();
            if (code == 401 || code == 403 && ME.equals(path)) throw new Expired();
            boolean delete = "DELETE".equals(method);
            if (delete && code == 204) return null;
            if (code != (delete ? 202 : 200) || http.getContentLengthLong() > MAX_BYTES)
                throw new Unavailable(code);
            try (InputStream input = http.getInputStream()) {
                ByteArrayOutputStream bytes = new ByteArrayOutputStream();
                byte[] buffer = new byte[8192];
                for (int n; (n = input.read(buffer)) != -1;) {
                    if (bytes.size() + n > MAX_BYTES) throw new Unavailable();
                    bytes.write(buffer, 0, n);
                }
                return new JSONObject(bytes.toString("UTF-8"));
            }
        } finally {
            http.disconnect();
        }
    }
}
