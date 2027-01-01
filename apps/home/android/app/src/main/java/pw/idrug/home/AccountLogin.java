package pw.idrug.home;

import android.app.Activity;
import android.content.ActivityNotFoundException;
import android.content.Intent;
import android.net.Uri;
import androidx.activity.result.ActivityResultLauncher;
import androidx.browser.auth.AuthTabIntent;
import androidx.browser.customtabs.CustomTabsClient;
import androidx.browser.customtabs.CustomTabsIntent;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.BufferedInputStream;
import java.io.Closeable;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.Base64;
import java.util.Locale;
import java.util.concurrent.TimeUnit;
import java.util.regex.Pattern;

/** Browser handoff supported by /login and api/security.py's loopback callback. */
final class AccountLogin implements Closeable {
    private static final long LIFETIME = TimeUnit.MINUTES.toNanos(5);
    private static final int LIMIT = 16384;
    private static final Pattern BEARER = Pattern.compile("[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+");
    private final ServerSocket listener;
    private final String state, host;
    private static final String RETURN_SCHEME = "pw.idrug.home.login";
    private volatile boolean authTab;
    private final long started = System.nanoTime();

    AccountLogin() throws IOException {
        byte[] random = new byte[32];
        new SecureRandom().nextBytes(random);
        state = Base64.getUrlEncoder().withoutPadding().encodeToString(random);
        listener = new ServerSocket();
        try {
            listener.bind(new InetSocketAddress(InetAddress.getByName("127.0.0.1"), 0), 4);
            listener.setSoTimeout(1000);
            host = "127.0.0.1:" + listener.getLocalPort();
        } catch (IOException e) {
            listener.close();
            throw e;
        }
    }

    // The existing server appends &jwt=...&id=... to the redirect. Put the
    // parameter list after # so the browser never includes it in a GET.
    String browserUrl() throws IOException {
        return AccountApi.SITE + "/login?redirect=" +
                URLEncoder.encode("http://" + host + "/auth#?state=" + state, "UTF-8");
    }

    boolean open(Activity host, ActivityResultLauncher<Intent> launcher, String url) {
        try {
            if (!browserUrl().equals(url) || listener.isClosed()) return false;
            Uri target = Uri.parse(url);
            String provider = CustomTabsClient.getPackageName(host, null);
            authTab = provider != null && CustomTabsClient.isAuthTabSupported(host, provider);
            if (authTab) {
                AuthTabIntent tab = new AuthTabIntent.Builder().build();
                tab.intent.setPackage(provider);
                tab.launch(launcher, target, RETURN_SCHEME);
            } else {
                CustomTabsIntent tab = new CustomTabsIntent.Builder().setShowTitle(true)
                        .setShareState(CustomTabsIntent.SHARE_STATE_OFF).build();
                if (provider != null) tab.intent.setPackage(provider);
                tab.launchUrl(host, target);
            }
            return true;
        } catch (IOException | ActivityNotFoundException | SecurityException | IllegalStateException e) {
            return false;
        }
    }

    @Override public void close() {
        try { listener.close(); } catch (IOException ignored) {}
    }

    String await() throws IOException {
        while (!listener.isClosed() && System.nanoTime() - started < LIFETIME) {
            try (Socket client = listener.accept()) {
                client.setSoTimeout(2500);
                String token = exchange(new BufferedInputStream(client.getInputStream()),
                        client.getOutputStream(), host, state, authTab);
                if (token != null && !listener.isClosed() && System.nanoTime() - started < LIFETIME) {
                    close();
                    return token;
                }
            } catch (SocketTimeoutException ignored) {
                // Check the deadline, including when a browser preconnects.
            } catch (IOException e) {
                if (listener.isClosed()) throw e;
            }
        }
        throw new SocketTimeoutException();
    }

    // A fixed, data-free URI can close the Auth Tab. Only the single-use
    // loopback POST is allowed to deliver credentials to the app.
    private static final String PAGE = """
        <!doctype html><html lang="ru"><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>iDrug Home</title>
        <style>
        body{margin:0;display:grid;place-items:center;min-height:100svh;background:#f1f5ee;color:#182118;font:16px/1.5 system-ui}
        main{margin:24px;padding:24px;max-width:24em;text-align:center;border-radius:24px;background:white}
        h1{font-size:23px;margin:0 0 12px;color:#326517}p{margin:0}
        @media(prefers-color-scheme:dark){body{background:#101411;color:#f0f4ee}main{background:#1c211e}h1{color:#bef48f}}
        </style>
        <main><h1>iDrug Home</h1><p role="status" id="status">Завершаем вход…</p></main>
        <script>
        (async () => {
          const values = new URLSearchParams(location.hash.slice(2));
          history.replaceState(null, "", "/auth");
          const status = document.getElementById("status");
          try {
            if (values.getAll("state").length !== 1 || values.getAll("jwt").length !== 1) throw Error();
            const r = await fetch("/complete", {method:"POST", credentials:"omit", redirect:"error",
              headers:{"Content-Type":"application/json"},
              body:JSON.stringify({state:values.get("state"),jwt:values.get("jwt")})});
            if (!r.ok) throw Error();
            status.textContent = "Подтверждение получено. Закройте эту вкладку, чтобы вернуться в аккаунт.";
            if (await r.text() === "return") location.replace("pw.idrug.home.login://done");
          } catch { status.textContent = "Не удалось завершить вход. Повторите попытку в iDrug Home."; }
        })();
        </script></html>
        """;

    static String exchange(InputStream in, OutputStream out, String host, String nonce) throws IOException {
        return exchange(in, out, host, nonce, false);
    }

    static String exchange(InputStream in, OutputStream out, String host, String nonce, boolean autoReturn) throws IOException {
        StringBuilder headers = new StringBuilder();
        while (headers.length() < LIMIT) {
            int b = in.read();
            if (b < 0 || b > 127) return null;
            headers.append((char) b);
            int n = headers.length();
            if (n >= 4 && b == '\n' && headers.substring(n - 4).equals("\r\n\r\n")) break;
        }
        if (headers.length() >= LIMIT) return null;
        String[] lines = headers.toString().split("\r\n");
        if (lines.length < 2) return null;
        boolean get = lines[0].equals("GET /auth HTTP/1.1");
        if (!get && !lines[0].equals("POST /complete HTTP/1.1")) return null;
        boolean validHost = false, origin = false, json = false;
        int length = -1;
        for (int i = 1; i < lines.length; i++) {
            int colon = lines[i].indexOf(':');
            if (colon < 1) return null;
            String value = lines[i].substring(colon + 1).trim();
            switch (lines[i].substring(0, colon).toLowerCase(Locale.ROOT)) {
                case "host" -> {
                    if (validHost || !value.equals(host)) return null;
                    validHost = true;
                }
                case "origin" -> {
                    if (origin || !value.equals("http://" + host)) return null;
                    origin = true;
                }
                case "content-type" -> json = value.equalsIgnoreCase("application/json");
                case "transfer-encoding" -> { return null; }
                case "content-length" -> {
                    if (length >= 0 || !value.matches("[0-9]{1,5}")) return null;
                    length = Integer.parseInt(value);
                }
            }
        }
        if (!validHost) return null;
        if (get && length <= 0) {
            reply(out, PAGE);
            return null;
        }
        if (get || !origin || !json || length < 1 || length > LIMIT) return null;
        byte[] body = new byte[length];
        for (int offset = 0; offset < length;) {
            int n = in.read(body, offset, length - offset);
            if (n <= 0) return null;
            offset += n;
        }
        try {
            JSONObject data = new JSONObject(new String(body, StandardCharsets.UTF_8));
            if (!nonce.equals(data.opt("state")) || !(data.opt("jwt") instanceof String token) ||
                    !BEARER.matcher(token).matches()) return null;
            reply(out, autoReturn ? "return" : "");
            return token;
        } catch (JSONException ignored) {
            return null;
        }
    }

    private static void reply(OutputStream out, String page) throws IOException {
        byte[] body = page.getBytes(StandardCharsets.UTF_8);
        String headers = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n" +
                "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nX-Content-Type-Options: nosniff\r\n" +
                "Content-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; " +
                "frame-ancestors 'none'; base-uri 'none'; form-action 'none'\r\n" +
                "Connection: close\r\nContent-Length: " + body.length + "\r\n\r\n";
        out.write(headers.getBytes(StandardCharsets.US_ASCII));
        out.write(body);
        out.flush();
    }
}
