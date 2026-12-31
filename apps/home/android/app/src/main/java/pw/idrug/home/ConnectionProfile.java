package pw.idrug.home;

import org.json.JSONArray;
import org.json.JSONException;
import org.json.JSONObject;

import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.net.URI;
import java.net.URLDecoder;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.Base64;
import java.util.Collections;
import java.util.LinkedHashMap;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.regex.Pattern;

/** Only the licensed Moscow XHTTP relay from the iDrug manual link catalogue.
 * Build a new outbound field by field. Neither a whole config nor server-supplied
 * JSON objects are passed to the router. */
final class ConnectionProfile {
    private ConnectionProfile() {}

    static final int MAX_BYTES = 256 * 1024;
    // Only independently operated relays with the same /community/ contract
    // belong here. The CDN, WL and country-specific paths have other policies.
    private static final List<String> RELAYS = Collections.singletonList("media.speleozabros.ru");
    private static final String PATH = "/connect/community/";
    private static final List<String> FIELDS = Arrays.asList("encryption", "type", "security", "sni",
            "pbk", "sid", "fp", "path", "mode", "host", "extra");
    private static final Pattern UUID = Pattern.compile("[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}");
    private static final Pattern LABEL = Pattern.compile("[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?");
    // routing/profile_policy.py inserts these Xray-only scheduling defaults
    // into the manual link catalogue. Never copy arbitrary "extra" into sing-box.
    private static final String PADDING = "\"xPaddingBytes\"\\s*:\\s*\"100-1000\"";
    private static final String XMUX = "\"xmux\"\\s*:\\s*\\{\\s*\"maxConcurrency\"\\s*:\\s*\"16-32\""
            + "\\s*,\\s*\"hMaxRequestTimes\"\\s*:\\s*\"600-900\""
            + "\\s*,\\s*\"hMaxReusableSecs\"\\s*:\\s*\"1800-3000\"\\s*}";
    private static final Pattern EXTRA = Pattern.compile("\\s*\\{\\s*(?:" + XMUX + "(?:\\s*,\\s*" + PADDING
            + ")?|" + PADDING + "(?:\\s*,\\s*" + XMUX + ")?)\\s*}\\s*");

    // Keep backups outside the primary outbound serialized by earlier panels.
    private static final class Selected extends JSONObject {
        final JSONArray backups = new JSONArray();
    }

    static JSONObject payload(JSONObject primary) throws JSONException {
        JSONObject body = new JSONObject().put("outbound", primary);
        if (primary instanceof Selected selected && selected.backups.length() > 0) {
            body.put("backups", selected.backups);
        }
        return body;
    }

    /** Never propagate parsing diagnostics, which can include a credential-bearing URI. */
    static final class Unsupported extends IOException {
        Unsupported() { super("В этой подписке нет совместимого профиля iDrug для роутера."); }
    }

    static JSONObject read(InputStream input) throws IOException {
        ByteArrayOutputStream buffer = new ByteArrayOutputStream();
        byte[] chunk = new byte[8192];
        for (int n; (n = input.read(chunk)) != -1;) {
            if (buffer.size() + n > MAX_BYTES) throw new Unsupported();
            buffer.write(chunk, 0, n);
        }
        try {
            String body = decode(buffer.toByteArray()).trim();
            if (!body.contains("://")) {
                body = decode(Base64.getDecoder().decode(body.replace("\n", "").replace("\r", ""))).trim();
            }
            if (!body.startsWith("vless://")) throw new Unsupported();
            Map<String,Selected> matches = new LinkedHashMap<>();
            int lines = 0;
            for (String line : body.split("\\r?\\n")) {
                if (++lines > 256 || line.length() > 8192) throw new Unsupported();
                if (line.isEmpty()) continue;
                URI link = URI.create(line);
                if (!"vless".equals(link.getScheme()) || !RELAYS.contains(link.getHost()) || link.getPort() != 443) continue;
                Map<String,String> params = parameters(link.getRawQuery());
                if (!PATH.equals(params.get("path"))) continue;
                if (matches.containsKey(link.getHost())) throw new Unsupported();
                matches.put(link.getHost(), outbound(link, params));
            }
            if (matches.isEmpty()) throw new Unsupported();
            var ordered = matches.values().iterator();
            Selected primary = ordered.next();
            while (ordered.hasNext() && primary.backups.length() < 2) primary.backups.put(ordered.next());
            return primary;
        } catch (IllegalArgumentException | JSONException | java.nio.charset.CharacterCodingException ignored) {
            throw new Unsupported();
        }
    }

    private static String decode(byte[] bytes) throws java.nio.charset.CharacterCodingException {
        return StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(bytes)).toString();
    }

    private static Map<String,String> parameters(String query) throws IOException {
        if (query == null) throw new Unsupported();
        Map<String,String> values = new HashMap<>();
        for (String item : query.split("&", -1)) {
            int split = item.indexOf('=');
            if (split <= 0 || values.size() >= 24) throw new Unsupported();
            String key = item.substring(0, split);
            String value = URLDecoder.decode(item.substring(split + 1), "UTF-8");
            if (values.put(key, value) != null) throw new Unsupported();
        }
        return values;
    }

    private static boolean domain(String host) {
        if (host == null || host.length() > 253) return false;
        String[] parts = host.split("\\.", -1);
        if (parts.length < 2 || !parts[parts.length-1].matches("[a-zA-Z]{2,63}")) return false;
        for (String part : parts) if (!LABEL.matcher(part).matches()) return false;
        return true;
    }

    private static Selected outbound(URI link, Map<String,String> q) throws IOException, JSONException {
        String uuid = link.getRawUserInfo();
        String sni = q.get("sni"), host = q.getOrDefault("host", sni);
        String fp = q.getOrDefault("fp", ""), key = q.getOrDefault("pbk", ""), sid = q.getOrDefault("sid", "");
        if (uuid == null || !UUID.matcher(uuid).matches() || !link.getRawAuthority().equals(uuid + "@" + link.getHost() + ":443")
                || !link.getRawPath().isEmpty() || !FIELDS.containsAll(q.keySet())
                || !"none".equals(q.get("encryption")) || !"xhttp".equals(q.get("type"))
                || !"reality".equals(q.get("security")) || !"auto".equals(q.get("mode"))
                || !domain(sni) || !domain(host) || !("firefox".equals(fp) || "chrome".equals(fp))
                || !key.matches("[A-Za-z0-9_-]{43}") || !sid.matches("(?:[a-fA-F0-9]{2}){1,8}")
                || !Base64.getUrlEncoder().withoutPadding().encodeToString(Base64.getUrlDecoder().decode(key)).equals(key)) {
            throw new Unsupported();
        }
        if (q.containsKey("extra") && !EXTRA.matcher(q.get("extra")).matches()) throw new Unsupported();
        JSONObject tls = new JSONObject().put("enabled", true).put("server_name", sni)
                .put("utls", new JSONObject().put("enabled", true).put("fingerprint", fp))
                .put("alpn", new JSONArray().put("h2"))
                .put("reality", new JSONObject().put("enabled", true).put("public_key", key).put("short_id", sid));
        JSONObject transport = new JSONObject().put("type", "xhttp").put("host", host)
                .put("path", PATH).put("mode", "auto").put("x_padding_bytes", "100-1000");
        Selected selected = new Selected();
        selected.put("type", "vless").put("tag", "iDrug").put("server", link.getHost())
                .put("server_port", 443).put("uuid", uuid).put("tls", tls).put("transport", transport);
        return selected;
    }
}
