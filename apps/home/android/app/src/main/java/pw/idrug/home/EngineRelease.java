package pw.idrug.home;

import java.io.IOException;
import java.io.InputStream;
import java.net.CookieHandler;
import java.net.Proxy;
import java.net.URI;
import javax.net.ssl.HttpsURLConnection;

/** Public upstream archive. No iDrug session, device identifier, disk cache or saved redirect. */
final class EngineRelease {
    static final String VERSION = "1.12.17-extended-1.5.3";
    private static final String REPO = "https://github.com/shtorm-7/sing-box-extended";
    static final String SOURCE = REPO + "/tree/v" + VERSION;
    static final String LICENSE = REPO + "/blob/v" + VERSION + "/LICENSE";
    private static final URI ARCHIVE = URI.create(REPO + "/releases/download/v" + VERSION
            + "/sing-box-" + VERSION + "-linux-arm64.tar.gz");
    private static final int SIZE = 16_208_711;
    private static final String PIN = "f13ce6083fe43ffbbc748a41f29d5fbc3e5cab58ce515934768b49bb0f85c570";
    private static final String FAILED = "Не удалось загрузить и проверить движок с GitHub. Установка не началась.";

    private EngineRelease() {}

    interface Endpoint {
        HttpsURLConnection open(URI uri) throws IOException;
    }

    static byte[] download() throws IOException {
        return download(uri -> (HttpsURLConnection) uri.toURL().openConnection(Proxy.NO_PROXY));
    }

    static byte[] download(Endpoint endpoint) throws IOException {
        long start = System.nanoTime();
        URI uri = ARCHIVE;
        try {
            for (int hop = 0; hop <= 1; hop++) {
                // Refuse an ambient cookie store rather than modifying application-wide settings.
                if (CookieHandler.getDefault() != null) throw new IOException();
                HttpsURLConnection http = endpoint.open(uri);
                try {
                    http.setInstanceFollowRedirects(false);
                    http.setUseCaches(false);
                    http.setAllowUserInteraction(false);
                    http.setConnectTimeout(10_000);
                    http.setReadTimeout(15_000);
                    http.setRequestProperty("Accept-Encoding", "identity");
                    http.setRequestProperty("User-Agent", "iDrug-Home");
                    int status = http.getResponseCode();
                    if (hop == 0 && (status == 302 || status == 307)) {
                        uri = asset(http.getHeaderField("Location"));
                        continue;
                    }
                    if (status != 200 || http.getContentLengthLong() != SIZE) throw new IOException();
                    try (InputStream input = http.getInputStream()) {
                        byte[] archive = new byte[SIZE];
                        for (int pos = 0; pos < SIZE;) {
                            if (Thread.currentThread().isInterrupted() || System.nanoTime() - start > 90_000_000_000L)
                                throw new IOException();
                            int n = input.read(archive, pos, Math.min(64 * 1024, SIZE - pos));
                            if (n <= 0) throw new IOException();
                            pos += n;
                        }
                        if (input.read() != -1 || !PIN.equals(ReleaseApi.sha(archive))) throw new IOException();
                        return archive;
                    }
                } finally { http.disconnect(); }
            }
        } catch (IOException | RuntimeException ignored) {
            // HTTP and URI exceptions may include the temporary signed URL.
        }
        throw new IOException(FAILED);
    }

    private static URI asset(String location) throws IOException {
        if (location == null || location.length() > 8192) throw new IOException();
        URI uri = URI.create(location);
        if (!"https".equals(uri.getScheme()) || !"release-assets.githubusercontent.com".equals(uri.getRawAuthority())
                || uri.getRawFragment() != null || uri.getRawPath().isEmpty()) throw new IOException();
        return uri;
    }
}
