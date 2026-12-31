package pw.idrug.home;

import static org.junit.Assert.*;

import android.content.Intent;
import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;

import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.net.URL;
import java.nio.charset.StandardCharsets;
import java.security.cert.Certificate;
import javax.net.ssl.HttpsURLConnection;
import java.util.List;

@RunWith(RobolectricTestRunner.class)
public class RouterBindingTest {
    private static final String FINGERPRINT = "SHA256:router-test-01";
    private static final String ID = "home-fiuAztSj8iTmBOEtyHnqAGKDOGf27pOXuM7FRNj70sE";

    private static Intent create(String fingerprint, String model, String... clients) throws Exception {
        JSONArray lan = new JSONArray();
        for (String client : clients) lan.put(client);
        JSONObject state = new JSONObject().put("model",model).put("release","24.10.3").put("lan",lan);
        return RouterBinding.attach(new Intent(),fingerprint,state);
    }

    @Test public void stableIdOnlyDependsOnTheRouterAndNeverEmbedsTheLan() throws Exception {
        Intent first = create(FINGERPRINT,"Cudy WR3000S","Телевизор","Телефон");
        Intent second = create(FINGERPRINT,"Cudy WR3000S v2","Новый компьютер");
        Intent another = create("SHA256:router-test-02","Cudy WR3000S","Телевизор","Телефон");
        assertEquals(ID,first.getStringExtra("hardware"));
        assertEquals(ID,second.getStringExtra("hardware"));
        assertNotEquals(ID,another.getStringExtra("hardware"));
        assertFalse(first.getExtras().containsKey("fingerprint"));
        RouterBinding router = RouterBinding.from(first);
        assertEquals(java.util.Set.of("hardware","model","release"), first.getExtras().keySet());
        assertFalse(second.hasExtra("lan"));
        assertEquals("Cudy WR3000S",router.model());
        assertEquals("Cudy WR3000S / Home fiuAztSj8iTm",router.slotName());
        assertFalse(router.slotName().contains("Телевизор"));
        assertFalse(router.slotName().contains(FINGERPRINT));
        assertThrows(IOException.class, () -> RouterBinding.from(new Intent()));
        assertThrows(IOException.class, () -> RouterBinding.from(new Intent().putExtra("hardware", FINGERPRINT)));
    }

    @Test public void onlyAnActiveOpenWrtSlotWithOurIdentifierIsLinked() throws Exception {
        RouterBinding router = RouterBinding.from(create(FINGERPRINT, "Cudy WR3000S"));
        RouterBinding updated = RouterBinding.from(create(FINGERPRINT, "Cudy WR3000S v2"));
        RouterBinding different = RouterBinding.from(create("SHA256:router-test-02","Cudy WR3000S"));
        JSONObject slot = new JSONObject().put("os","OpenWrt").put("state","active")
                .put("model",router.slotName()).put("id","dev_sample");
        assertTrue(router.matches(slot));
        assertTrue(updated.matches(slot));
        assertFalse(different.matches(slot));
        for (String status : List.of("removing","removed","pending",""))
            assertFalse(router.matches(slot.put("state",status)));
        assertFalse(router.matches(slot.put("state","active").put("os","Android")));
        assertFalse(router.matches(slot.put("os","OpenWrt").put("model",router.model())));
        assertFalse(router.matches(slot.put("model",router.slotName()+"!")));
        assertFalse(router.matches(new JSONObject()));
    }

    @Test public void aModelCanNeverAddHeadersOrCrowdOutTheSlotId() throws Exception {
        RouterBinding router = RouterBinding.from(create(FINGERPRINT,"WR3000S\r\nX-Test: bad " + "x".repeat(90)));
        assertTrue(router.model().matches("[A-Za-z0-9 ._+-]{1,64}"));
        assertTrue(router.slotName().length() <= 96);
        assertTrue(router.slotName().endsWith(" / Home fiuAztSj8iTm"));
        assertEquals("Cudy WR3000S",RouterBinding.from(create(FINGERPRINT,"")).model());
    }

    @Test public void onlyCanonicalSubscriptionLinksAreAccepted() throws Exception {
        assertTrue(RouterBinding.allowed("https://idrug.pw/sub/example.signature_42-A"));
        assertTrue(RouterBinding.allowed("https://idrug.pw/api/v1/users/fb_example/sub?token=test-token"));
        assertFalse(RouterBinding.allowed(null));
        for (String value : List.of("", "http://idrug.pw/sub/demo", "https://idrug.pw:8443/sub/demo",
                "https://idrug.pw.test.invalid/sub/demo", "https://idrug.pw@invalid.example/sub/demo",
                "https://user@idrug.pw/sub/demo", "https://idrug.pw/sub/demo/config.json",
                "https://idrug.pw/sub/demo?download=1", "https://idrug.pw/sub/demo#x",
                "https://idrug.pw/sub/..%2fprofile", "https://idrug.pw/sub/", "https://idrug.pw/sub/../profile",
                "https://idrug.pw/sub/xx\r\nHost: invalid.example", "https://idrug.pw/sub/" + "x".repeat(2048),
                "https://idrug.pw/api/v1/users/user/sub", "https://idrug.pw/api/v1/users/user/sub?token=",
                "https://idrug.pw/api/v1/users/user/sub?token=test&token=other",
                "https://idrug.pw/api/v1/users/user/sub?token=test&protocol=vless")) {
            assertFalse(value,RouterBinding.allowed(value));
        }
    }

    @Test public void deliveryUsesTheSameSlotOnlyAfterEndpointValidation() throws Exception {
        Intent target = create(FINGERPRINT, "Cudy WR3000S").putExtra("router", FINGERPRINT);
        RouterBinding router = RouterBinding.from(target);
        assertThrows(IOException.class, () -> RouterBinding.from(target.putExtra("router","other")));
        String address = "https://idrug.pw/sub/sample";
        class Fake extends HttpsURLConnection {
            boolean closed, read;
            int code = 200;
            Fake() throws Exception { super(new URL(address)); }
            @Override public int getResponseCode() { return code; }
            @Override public String getContentType() { return "text/plain; charset=utf-8"; }
            @Override public String getHeaderField(String name) { return null; }
            @Override public long getContentLengthLong() { return -1; }
            @Override public ByteArrayInputStream getInputStream() {
                read = true;
                return new ByteArrayInputStream(ConnectionProfileTest.LINK.getBytes(StandardCharsets.US_ASCII));
            }
            @Override public void disconnect() { closed = true; }
            @Override public void connect() { fail("Unexpected network request"); }
            @Override public boolean usingProxy() { return false; }
            @Override public String getCipherSuite() { return null; }
            @Override public Certificate[] getLocalCertificates() { return null; }
            @Override public Certificate[] getServerCertificates() { return null; }
        }
        Fake ok = new Fake();
        JSONObject out = router.connection(address, uri -> { assertEquals(address,uri.toString()); return ok; });
        assertEquals("vless",out.getString("type"));
        assertTrue(ok.closed && ok.read);
        assertFalse(ok.getInstanceFollowRedirects());
        assertFalse(ok.getUseCaches());
        assertEquals(ID,ok.getRequestProperty("X-HWID"));
        assertEquals(router.slotName(),ok.getRequestProperty("X-Device-Model"));
        assertEquals("OpenWrt",ok.getRequestProperty("X-Device-OS"));
        assertNull(ok.getRequestProperty("Authorization"));
        assertThrows(IOException.class, () -> router.connection("https://invalid.test/sub/sample",
                uri -> { throw new AssertionError("Unexpected endpoint"); }));
        for (int status : new int[]{302, 403, 503}) {
            Fake failed = new Fake();
            failed.code = status;
            assertThrows(IOException.class, () -> router.connection(address, uri -> failed));
            assertTrue(failed.closed);
            assertFalse(failed.read);
        }
        IOException error = assertThrows(IOException.class, () -> router.connection(address,
                uri -> { throw new IOException(address); }));
        assertFalse(error.getMessage().contains(address));
        assertNull(error.getCause());
    }
}
