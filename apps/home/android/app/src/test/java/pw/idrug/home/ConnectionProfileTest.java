package pw.idrug.home;

import static org.junit.Assert.*;

import org.json.JSONObject;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;

import java.io.ByteArrayInputStream;
import java.nio.charset.StandardCharsets;
import java.util.Base64;

@RunWith(RobolectricTestRunner.class)
public class ConnectionProfileTest {
    private static final String UUID = "00000000-0000-4000-8000-000000000001";
    private static final String PUBLIC = Base64.getUrlEncoder().withoutPadding().encodeToString(new byte[32]);
    static final String LINK = "vless://" + UUID + "@media.speleozabros.ru:443?security=reality"
            + "&type=xhttp&encryption=none&fp=firefox&sni=front.example&host=host.example&mode=auto"
            + "&pbk=" + PUBLIC + "&sid=0123456789abcdef&path=%2Fconnect%2Fcommunity%2F";

    private JSONObject read(String text) throws Exception {
        return ConnectionProfile.read(new ByteArrayInputStream(text.getBytes(StandardCharsets.UTF_8)));
    }

    @Test public void decodesOneLicensedEntryWithoutCopyingOtherLinksOrRelyingOnLabels() throws Exception {
        String other = LINK.replace("community","other") + "#Москва%20·%20Мультихоп";
        String link = LINK + "&extra=%7B%22xPaddingBytes%22%3A%22100-1000%22%7D#Renamed";
        String body = other + "\r\n" + link + "\r\n" + LINK.replace("media.speleozabros.ru", "unrelated.invalid");
        String encoded = Base64.getEncoder().encodeToString(body.getBytes(StandardCharsets.UTF_8));
        JSONObject out = read(encoded);
        assertEquals(read(LINK).toString(), out.toString());
        assertEquals(7, out.length());
        assertEquals("vless", out.getString("type"));
        assertEquals("iDrug", out.getString("tag"));
        assertEquals("media.speleozabros.ru", out.getString("server"));
        assertEquals(443, out.getInt("server_port"));
        assertEquals(UUID, out.getString("uuid"));
        JSONObject tls = out.getJSONObject("tls");
        assertTrue(tls.getBoolean("enabled"));
        assertEquals("front.example", tls.getString("server_name"));
        assertEquals("h2", tls.getJSONArray("alpn").getString(0));
        assertEquals("firefox", tls.getJSONObject("utls").getString("fingerprint"));
        assertTrue(tls.getJSONObject("utls").getBoolean("enabled"));
        assertTrue(tls.getJSONObject("reality").getBoolean("enabled"));
        assertEquals(PUBLIC, tls.getJSONObject("reality").getString("public_key"));
        assertEquals("0123456789abcdef", tls.getJSONObject("reality").getString("short_id"));
        JSONObject transport = out.getJSONObject("transport");
        assertEquals(5, transport.length());
        assertEquals("xhttp", transport.getString("type"));
        assertEquals("auto", transport.getString("mode"));
        assertEquals("100-1000", transport.getString("x_padding_bytes"));
        assertEquals("/connect/community/", transport.getString("path"));
        assertEquals("host.example", transport.getString("host"));
        assertFalse(out.toString().contains("Renamed"));
    }

    @Test public void acceptsOnlyKnownXmuxAndNeverUsesTheCdnAsAReserve() throws Exception {
        String xmux = "\"xmux\":{\"maxConcurrency\":\"16-32\",\"hMaxRequestTimes\":\"600-900\","
                + "\"hMaxReusableSecs\":\"1800-3000\"}";
        String padding = "\"xPaddingBytes\":\"100-1000\"";
        String alternatives = LINK.replace("media.", "cdn.") + "\n" + LINK.replace("media.", "wl.") + "\n"
                + LINK.replace("community", "other") + "\n";
        for (String extra : new String[]{xmux, xmux+","+padding, padding+", "+xmux}) {
            String catalogue = alternatives + LINK + "&extra=" + java.net.URLEncoder.encode("{"+extra+"}", "UTF-8");
            JSONObject body = ConnectionProfile.payload(read(catalogue));
            assertEquals(1, body.length());
            assertEquals(read(LINK).toString(), body.getJSONObject("outbound").toString());
            assertFalse(body.has("backups"));
        }
        for (String invalid : new String[]{xmux+","+xmux, xmux+",\"headers\":{}", xmux.replace("16-32","64-256")}) {
            assertThrows(ConnectionProfile.Unsupported.class, () -> read(LINK + "&extra="
                    + java.net.URLEncoder.encode("{"+invalid+"}", "UTF-8")));
        }
    }

    @Test public void rejectsForeignAmbiguousAndMalformedProfilesWithoutDiagnostics() throws Exception {
        String[] invalid = {"", "%%%", "{\"outbound\":\"" + LINK + "\"}", LINK+"\n"+LINK,
                LINK.replace("443?", "8443?"), LINK.replace("media.", "other."),
                LINK.replace("ru:443", "ru.example:443"), LINK.replace("vless:", "https:"),
                LINK.replace("443?", "443/ignored?"), LINK.replace(UUID,"malformed"),
                LINK.replace("firefox","bogus"), LINK.replace("xhttp","tcp"), LINK.replace("reality","tls"),
                LINK.replace("community","other"), LINK.replace("%2Fcommunity", "%2F..%2Fcommunity"),
                LINK.replace("front.example","192.168.1.1"), LINK.replace("host.example","bad..example"),
                LINK.replace("host.example","bad%0d%0aexample.org"), LINK.replace("mode=auto","mode=stream-one"),
                LINK.replace("0123456789abcdef","001"), LINK.replace(PUBLIC, "wrong"),
                LINK.replace(PUBLIC, PUBLIC.substring(0,42)+"B"), LINK+"&sni=foreign.example",
                LINK+"&detour=foreign", LINK+"&extra=%7B%22downloadSettings%22%3A%7B%7D%7D",
                LINK+"&extra=%7B%22xPaddingBytes%22%3A%220-65535%22%7D", LINK+"%zz",
                LINK+"#"+"x".repeat(ConnectionProfile.MAX_BYTES)};
        for (String value : invalid) {
            var e = assertThrows(ConnectionProfile.Unsupported.class, () -> read(value));
            assertNull(e.getCause());
            assertFalse(e.getMessage().contains(UUID));
        }
    }
}
