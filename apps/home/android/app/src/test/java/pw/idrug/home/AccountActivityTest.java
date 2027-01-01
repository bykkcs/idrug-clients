package pw.idrug.home;

import static org.junit.Assert.*;


import org.json.JSONObject;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;



import java.util.ArrayList;
import java.util.List;

@RunWith(RobolectricTestRunner.class)
public class AccountActivityTest {
    private static String reply(int status, String body) throws Exception {
        return new JSONObject().put("status", status).put("body", body).toString();
    }

    private static final String READY = "{\"demo\":false,\"system\":{\"vpnReady\":true,\"vpnHome\":true}}";
    private static final String SAVED = "{\"demo\":false,\"system\":{\"vpnReady\":true,\"vpnHome\":true,\"vpnPilot\":{\"active\":false}}}";
    private static final String ACTIVE = "{\"active\":true,\"scope\":\"home\"}";

    @Test public void onlyHomeCanBeActivatedAndReplacementIsExplicit() throws Exception {
        for (boolean replacing : new boolean[]{false, true}) {
            List<String> calls = new ArrayList<>();
            AccountActivity.activate((method, path, body) -> {
                calls.add(method + " " + path);
                if (method.equals("GET")) {
                    assertTrue(body.isEmpty());
                    return reply(200, replacing ? SAVED : READY);
                }
                JSONObject payload = new JSONObject(body);
                assertEquals(2, payload.length());
                assertEquals("home", payload.getString("scope"));
                assertEquals("vless", payload.getJSONObject("outbound").getString("type"));
                return reply(200, ACTIVE);
            }, () -> {
                calls.add("fetch");
                return new JSONObject().put("type","vless");
            }, replacing);
            assertEquals(List.of("GET /api/v1/snapshot", "fetch", "POST /api/v1/connect"),calls);
        }
    }

    @Test public void noSlotConsumedWithoutHomeCapabilityOrConsentToReplace() {
        for (String invalid : List.of("{}", "{\"demo\":false,\"system\":{}}", READY.replace("false","true"),
                READY.replace("true","false"), READY.replace("true","\"true\""), SAVED,
                READY.replace("vpnHome","legacy"), READY.replace("true}}","\"true\"}}"))) {
            assertThrows(AccountActivity.ConnectionError.class, () -> AccountActivity.activate((m,p,b) -> {
                assertEquals("GET",m);
                return reply(200,invalid);
            }, () -> { throw new AssertionError("must not request a subscription"); }, false));
        }
    }

    @Test public void onlyExplicitHomeSuccessIsAcceptedAndRawErrorsStayPrivate() {
        for (int code : new int[]{200,400,404,503}) {
            for (String body : List.of("{\"active\":false,\"error\":\"private\"}", "{\"active\":true}",
                    ACTIVE.replace("home","phone"), ACTIVE.replace("true", "\"true\""))) {
                var failure = assertThrows(AccountActivity.ConnectionError.class, () ->
                        AccountActivity.activate((m,p,b) -> "GET".equals(m) ? reply(200, READY)
                                : reply(code, body), JSONObject::new, false));
                assertFalse(failure.getMessage().contains("private"));
            }
        }
    }
}
