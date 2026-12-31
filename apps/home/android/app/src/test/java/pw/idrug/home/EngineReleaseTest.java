package pw.idrug.home;

import static org.junit.Assert.*;

import org.junit.Test;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.net.URI;
import java.net.URL;
import java.security.cert.Certificate;
import java.util.ArrayList;
import java.util.List;
import javax.net.ssl.HttpsURLConnection;

/** Isolated HTTP fixtures. No network, Android credential store or real archive. */
public class EngineReleaseTest {
    private static final String DOWNLOAD = "https://github.com/shtorm-7/sing-box-extended/releases/download/"
            + "v1.12.17-extended-1.5.3/sing-box-1.12.17-extended-1.5.3-linux-arm64.tar.gz";
    private static final String ASSET = "https://release-assets.githubusercontent.com/github-production-release-asset/a?sig=temporary";
    private static final int SIZE = 16_208_711;
    private static final class Reply extends HttpsURLConnection {
        final int code;
        final String redirect;
        long length = SIZE;
        byte[] content = new byte[0];
        boolean read, closed;
        Reply(int code, String redirect) throws IOException {
            super(new URL(DOWNLOAD));
            this.code = code;
            this.redirect = redirect;
        }
        @Override public int getResponseCode() {
            assertFalse(getUseCaches());
            assertFalse(getAllowUserInteraction());
            assertFalse(getInstanceFollowRedirects());
            assertTrue(getConnectTimeout() > 0 && getReadTimeout() > 0);
            assertEquals("GET", getRequestMethod());
            assertEquals("identity", getRequestProperty("Accept-Encoding"));
            for (String name : List.of("Authorization", "Cookie", "X-HWID", "Referer"))
                assertNull(name, getRequestProperty(name));
            return code;
        }
        @Override public long getContentLengthLong() { return length; }
        @Override public String getHeaderField(String name) { return "Location".equals(name) ? redirect : null; }
        @Override public ByteArrayInputStream getInputStream() {
            read = true;
            return new ByteArrayInputStream(content);
        }
        @Override public void disconnect() { closed = true; }
        @Override public void connect() { fail("Unexpected network request"); }
        @Override public boolean usingProxy() { return false; }
        @Override public String getCipherSuite() { return null; }
        @Override public Certificate[] getLocalCertificates() { return null; }
        @Override public Certificate[] getServerCertificates() { return null; }
    }

    @Test public void redirectsOnlyOnceToTheExactReleaseAssetAuthority() throws Exception {
        Reply first = new Reply(302, ASSET);
        Reply second = new Reply(307, ASSET);
        List<URI> requests = new ArrayList<>();
        IOException failure = assertThrows(IOException.class, () -> EngineRelease.download(uri -> {
            requests.add(uri);
            return requests.size() == 1 ? first : second;
        }));
        assertEquals(List.of(URI.create(DOWNLOAD), URI.create(ASSET)), requests);
        assertTrue(first.closed && second.closed);
        assertFalse(first.read || second.read);
        assertFalse(failure.getMessage().contains("temporary"));
        assertTrue(EngineRelease.SOURCE.endsWith("/tree/v1.12.17-extended-1.5.3"));
        assertTrue(EngineRelease.LICENSE.endsWith("/blob/v1.12.17-extended-1.5.3/LICENSE"));
    }

    @Test public void rejectsUntrustedRedirectsAndRedactsTheSignedUrl() throws Exception {
        for (String target : List.of("http://release-assets.githubusercontent.com/file",
                "https://release-assets.githubusercontent.com.invalid/file", "https://github.com/file",
                "https://login@release-assets.githubusercontent.com/file", "https://release-assets.githubusercontent.com:443/file",
                ASSET+"#fragment", "//release-assets.githubusercontent.com/file", ASSET+" bad")) {
            Reply reply = new Reply(302, target);
            assertThrows(IOException.class, () -> EngineRelease.download(uri -> {
                assertEquals(URI.create(DOWNLOAD), uri);
                return reply;
            }));
            assertTrue(reply.closed);
            assertFalse(reply.read);
        }
        IOException error = assertThrows(IOException.class, () -> EngineRelease.download(uri -> {
            throw new IOException(ASSET);
        }));
        assertFalse(error.getMessage().contains("temporary"));
        assertNull(error.getCause());
    }

    @Test public void rejectsUnexpectedLengthsTruncationExtraBytesAndWrongDigest() throws Exception {
        for (int length : new int[]{-1, SIZE-1, SIZE+1}) {
            Reply file = new Reply(200, null);
            file.length = length;
            assertThrows(IOException.class, () -> EngineRelease.download(uri -> file));
            assertTrue(file.closed);
            assertFalse(file.read);
        }
        for (int actual : new int[]{12, SIZE+1, SIZE}) {
            Reply file = new Reply(200, null);
            file.content = new byte[actual];
            assertThrows(IOException.class, () -> EngineRelease.download(uri -> file));
            assertTrue(file.closed && file.read);
        }
    }
}
