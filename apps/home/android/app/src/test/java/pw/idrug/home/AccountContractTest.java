package pw.idrug.home;

import static org.junit.Assert.*;

import org.json.JSONArray;
import org.json.JSONObject;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;

import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;

@RunWith(RobolectricTestRunner.class)
public class AccountContractTest {
    private static final String HOST = "127.0.0.1:23456";

    @Test public void refreshUsesOnlyValidReplacementFromMe() throws Exception {
        JSONObject response = new JSONObject().put("user", new JSONObject());
        AccountApi api = new AccountApi((method, path, token, form, guest) -> response);
        String old = "old.mock.jwt";
        assertEquals(old, api.profile(old).sessionToken(old));
        response.put("jwt", "malformed");
        assertEquals(old, api.profile(old).sessionToken(old));
        response.put("jwt", "new.mock.jwt");
        assertEquals("new.mock.jwt", api.profile(old).sessionToken(old));
    }

    @Test public void localLogoutInvalidatesInFlightUpdatesAndNoLockMeansNoStorage() {
        android.content.Context context = org.robolectric.RuntimeEnvironment.getApplication();
        AccountSession.clear(context);
        long old = AccountSession.generation();
        assertFalse(AccountSession.store(context, "test.mock.jwt", true, old));
        assertEquals("test.mock.jwt", AccountSession.restore(context));
        assertFalse(context.getSharedPreferences("account-v1", 0).contains("sealed"));
        AccountSession.clear(context);
        assertFalse(AccountSession.store(context, "test.mock.jwt", false, old));
        assertNull(AccountSession.restore(context));
    }

    @Test public void activeAccountAndServerPricesUseTheSupportedRequests() throws Exception {
        List<String> calls = new ArrayList<>();
        AccountApi api = new AccountApi((method, path, token, form, guest) -> {
            assertEquals("fake-session", token);
            calls.add(path);
            if (!path.equals("/api/pay")) assertNull(form);
            return switch (path) {
                case "/api/v1/me" -> new JSONObject()
                        .put("user", new JSONObject().put("first_name","Анна").put("last_name",JSONObject.NULL)
                                .put("email","user@example.invalid"))
                        .put("subscription", new JSONObject().put("status","active")
                                .put("subscription_url","https://idrug.pw/sub/test-fixture")
                                .put("ready",true).put("days_left",12))
                        .put("prices", new JSONObject().put("365",995).put("30",100).put("none",42))
                        .put("durations",new JSONObject().put("30","Месяц"));
                case "/api/v1/me/devices" -> new JSONObject()
                        .put("used",2).put("limit",4).put("available",2)
                        .put("devices",new JSONArray().put(new JSONObject().put("name","Cudy")
                                .put("id","dev_example").put("state","active"))
                                .put(new JSONObject().put("state","removing")));
                case "/api/pay" -> {
                    assertEquals("location=vless_bundle&source=android&duration=30",form);
                    yield new JSONObject().put("success",true).put("payment_url","https://pay.mulenpay.ru/test");
                }
                default -> throw new AssertionError(path);
            };
        });
        var account = api.profile("fake-session");
        assertEquals("Анна", account.name);
        assertEquals("user@example.invalid",account.email);
        assertTrue(account.ready);
        assertEquals(12,account.days);
        assertFalse(account.subscriptionUrl().isEmpty());
        assertEquals(2,account.offers.size());
        assertEquals(new AccountApi.Offer(30,100,"Месяц"),account.offers.get(0));
        var devices = api.devices("fake-session");
        assertEquals(2,devices.available);
        assertEquals(2,devices.used);
        assertEquals(4,devices.limit);
        assertEquals("dev_example",devices.slots.get(0).getString("id"));
        assertEquals(List.of("/api/v1/me","/api/v1/me/devices"),calls);
        assertEquals("https://pay.mulenpay.ru/test",api.checkout("fake-session",account.offers.get(0)));
        assertEquals(List.of("/api/v1/me","/api/v1/me/devices","/api/pay"),calls);
    }

    @Test public void pendingOrExpiredSubscriptionsAreNotPassedToTheRouter() throws Exception {
        JSONObject profile = new JSONObject().put("user",new JSONObject().put("username","Reader"));
        assertTrue(new AccountApi.Profile(profile).subscriptionUrl().isEmpty());
        JSONObject sub = new JSONObject().put("subscription_url","https://example.invalid/unused")
                .put("ready",true).put("status","expired");
        assertTrue(new AccountApi.Profile(profile.put("subscription",sub)).subscriptionUrl().isEmpty());
        sub.put("status","active").put("provisioning",true);
        assertTrue(new AccountApi.Profile(profile).subscriptionUrl().isEmpty());
    }

    @Test public void anActiveAccountCannotSupplyAnArbitraryEndpoint() throws Exception {
        JSONObject sub = new JSONObject().put("ready",true).put("status","active");
        JSONObject profile = new JSONObject().put("user",new JSONObject()).put("subscription",sub);
        for (String url : List.of("https://example.invalid/sub/test", "https://idrug.pw/sub/test/config.json",
                "https://idrug.pw/sub/test?profile=other", " https://idrug.pw/sub/test")) {
            sub.put("subscription_url",url);
            assertTrue(new AccountApi.Profile(profile).subscriptionUrl().isEmpty());
        }
    }

    @Test public void checkoutIsRestrictedToThePaymentProvider() throws Exception {
        assertTrue(AccountApi.provider("https://mulenpay.com/pay"));
        assertTrue(AccountApi.provider("https://pay.mulenpay.ru:443/order"));
        for (String url : List.of("http://mulenpay.com/order", "https://mulenpay.ru.example.org/",
                "https://badmulenpay.com/", "https://mulenpay.com@bad.example/", "https://id@mulenpay.ru/",
                "https://mulenpay.ru:4443/", "https://bad.invalid\\@pay.mulenpay.ru/", "javascript:void(0)")) {
            assertFalse(AccountApi.provider(url));
        }
        AccountApi api = new AccountApi((method,path,token,form,guest) -> new JSONObject()
                .put("success",true).put("payment_url","https://example.invalid/"));
        assertThrows(AccountApi.Unavailable.class,
                () -> api.checkout("example",new AccountApi.Offer(30,100,"Месяц")));
    }

    private String callback(String request, ByteArrayOutputStream out) throws Exception {
        return AccountLogin.exchange(new ByteArrayInputStream(request.getBytes(StandardCharsets.US_ASCII)),
                out, HOST, "single-use-state");
    }

    @Test public void callbackUsesOnlyLoopbackAndNeverReflectsTheGrant() throws Exception {
        ByteArrayOutputStream output = new ByteArrayOutputStream();
        String get = "GET /auth HTTP/1.1\r\nHost: " + HOST + "\r\n\r\n";
        assertNull(callback(get, output));
        String page = output.toString("UTF-8");
        assertTrue(page.contains("Cache-Control: no-store"));
        assertTrue(page.contains("Referrer-Policy: no-referrer"));
        assertTrue(page.indexOf("history.replaceState") < page.indexOf("fetch("));
        assertFalse(page.contains("single-use-state"));
        output.reset();
        String body = "{\"state\":\"single-use-state\",\"jwt\":\"example.payload.signature\"}";
        String post = "POST /complete HTTP/1.1\r\nHost: " + HOST + "\r\nOrigin: http://" + HOST
                + "\r\nContent-Type: application/json\r\nContent-Length: " + body.length() + "\r\n\r\n" + body;
        for (String invalid : List.of(get.replace("/auth ", "/auth?jwt=invalid "),
                post.replace("Origin: http://" + HOST,"Origin: https://example.invalid"),
                post.replace("Host: " + HOST,"Host: example.invalid"),
                post.replace("single-use-state","different--state"),post.replace("example.", "example/"),
                post.replace("application/json","text/plain"),post.substring(0, post.length()-1))) {
            assertNull(callback(invalid, output));
            assertEquals(0,output.size());
        }
        assertEquals("example.payload.signature", callback(post,output));
        assertFalse(output.toString("UTF-8").contains("example.payload.signature"));
        assertFalse(output.toString("UTF-8").endsWith("return"));
        output.reset();
        assertEquals("example.payload.signature", AccountLogin.exchange(
                new ByteArrayInputStream(post.getBytes(StandardCharsets.US_ASCII)), output, HOST, "single-use-state", true));
        assertTrue(output.toString("UTF-8").endsWith("return"));
        assertFalse(output.toString("UTF-8").contains("example.payload.signature"));
    }
    private static final String DEVICE = "dev_" + "a".repeat(32);

    @Test public void unlinkRequiresPersonalPermissionAndMatchesTheExactAcknowledgement() throws Exception {
        JSONObject row = new JSONObject().put("id",DEVICE).put("state","active")
                .put("is_mine",true).put("can_delete",true);
        List<String> calls = new ArrayList<>();
        JSONObject payload = new JSONObject().put("used",1).put("limit",3).put("available",2)
                .put("devices",new JSONArray().put(row));
        var list = new AccountApi.Devices(payload);
        JSONObject pending = new JSONObject().put("status","removing").put("device_id",DEVICE);
        AccountApi api = new AccountApi((method,path,token,body,guest) -> {
            assertFalse(guest);
            assertEquals("DELETE",method);
            assertEquals("/api/v1/me/devices/" + DEVICE,path);
            assertNull(body);
            calls.add(path);
            return calls.size() == 1 ? null : pending;
        });
        for (String id : List.of("../me","dev_bad/other", DEVICE + "?x",DEVICE.substring(1))) {
            row.put("id",id);
            assertThrows(AccountApi.Unavailable.class, () -> api.unlink("local",list,row));
        }
        row.put("id",DEVICE);
        for (String field : List.of("is_mine","can_delete")) {
            for (Object bad : List.of(false,"true",1,JSONObject.NULL)) {
                row.put(field,bad);
                assertThrows(AccountApi.Unavailable.class, () -> api.unlink("local",list,row));
            }
            row.put(field,true);
        }
        row.put("state","removing");
        assertThrows(AccountApi.Unavailable.class, () -> api.unlink("local",list,row));
        assertTrue(calls.isEmpty());
        row.put("state","active");
        assertTrue(api.unlink("local",list,row));
        assertFalse(api.unlink("local",list,row));
        pending.put("device_id","dev_" + "b".repeat(32));
        assertThrows(AccountApi.Unavailable.class, () -> api.unlink("local",list,row));
        assertEquals(3,calls.size());
        var personal = new AccountApi.Devices(payload.put("scope","account"));
        row.put("is_mine",false);
        assertTrue(AccountApi.removable(personal,row));
        assertFalse(AccountApi.removable(list,row));
        assertFalse(AccountApi.removable(personal,row.put("can_delete",false)));
    }

    @Test public void guestSupportAndAccountChatNeverShareCredentialsOrSendEmptyMessages() throws Exception {
        List<String> calls = new ArrayList<>();
        AccountApi api = new AccountApi((method,path,token,body,guest) -> {
            calls.add(path);
            if (path.endsWith("guest-session")) {
                assertTrue(guest);
                assertNull(token);
                return new JSONObject().put("guest_id","guest-test").put("token","guest.fixture");
            }
            assertEquals(guest ? "guest.fixture" : "private",token);
            if (path.endsWith("/conversation")) {
                assertEquals("GET",method);
                return new JSONObject().put("conversation",JSONObject.NULL);
            }
            assertEquals("POST",method);
            if (path.endsWith("/close")) return new JSONObject().put("ok",true);
            assertEquals("/api/v1/support/messages",path);
            assertEquals("Устройство",new JSONObject(body).getString("message"));
            assertEquals("devices",new JSONObject(body).getString("category"));
            return new JSONObject().put("status","open").put("id",1).put("messages",new JSONArray());
        });
        assertThrows(AccountApi.Unavailable.class, () -> api.message(null,"other"," "));
        assertThrows(AccountApi.Unavailable.class, () -> api.message(null,"untrusted","Test"));
        assertThrows(AccountApi.Unavailable.class, () -> api.message(null,"other","я".repeat(4001)));
        assertTrue(calls.isEmpty());
        assertNull(api.conversation(null));
        assertEquals(1,api.message(null,"devices"," Устройство ").getInt("id"));
        assertNull(api.conversation("private"));
        api.closeChat("private");
        assertEquals(5,calls.size());
    }

    @Test public void promoIsBoundToOnePlanAndLinksAreRestricted() throws Exception {
        var offer = new AccountApi.Offer(30,100,"Месяц");
        var longer = new AccountApi.Offer(90,250,"Три месяца");
        List<String> calls = new ArrayList<>();
        AccountApi api = new AccountApi((method,path,token,body,guest) -> {
            calls.add(path);
            if (path.equals("/api/promos/validate")) {
                JSONObject input = new JSONObject(body);
                assertEquals("ПРОМО+", input.getString("code"));
                assertEquals(30,input.getInt("duration"));
                return new JSONObject().put("ok",true).put("promo",new JSONObject()
                        .put("code","ПРОМО+").put("bonus_days",3).put("final_price_rub",70));
            }
            if (path.equals("/api/pay")) {
                assertTrue(body.endsWith("promo_code=%D0%9F%D0%A0%D0%9E%D0%9C%D0%9E%2B"));
                return new JSONObject().put("success",true).put("payment_url","https://mulenpay.ru/test");
            }
            return new JSONObject().put("url","https://idrug.pw.evil.test/r/notvalid");
        });
        var quote = api.promo("private",offer," ПРОМО+ ");
        assertEquals(70,quote.rubles());
        assertEquals(3,quote.bonus());
        assertThrows(AccountApi.Unavailable.class, () -> api.checkout("private",longer,quote));
        assertEquals(List.of("/api/promos/validate"),calls);
        assertEquals("https://mulenpay.ru/test",api.checkout("private",offer,quote));
        assertThrows(AccountApi.Unavailable.class, () -> api.referrals("private"));
        JSONObject me = new JSONObject().put("user",new JSONObject());
        for (String url : List.of("https://t.me@fake.test/contact?start=migrate", "https://t.me/contact?start=migrate&secret=1")) {
            me.put("telegram",new JSONObject().put("bot_url",url));
            assertTrue(new AccountApi.Profile(me).telegramLink.isEmpty());
        }
    }
    @Test public void freePlanDoesNotConsumeAnUnsupportedSlot() throws Exception {
        JSONObject me = new JSONObject().put("user",new JSONObject()).put("free_plan_available",true);
        assertTrue(new AccountApi.Profile(me).freeAvailable);
        var free = new AccountApi.Profile(me.put("subscription",new JSONObject()
                .put("plan","free_30gb").put("ready",true).put("status","active")
                .put("subscription_url","https://idrug.pw/sub/test-fixture")));
        assertTrue(free.ready);
        assertTrue(free.free);
        assertFalse(free.freeAvailable);
        assertTrue(free.subscriptionUrl().isEmpty());
        AccountApi api = new AccountApi((method,path,token,body,guest) -> {
            assertFalse(guest);
            assertEquals("POST",method);
            assertEquals("/api/v1/me/free",path);
            assertEquals("{}",body);
            return new JSONObject().put("plan","free_30gb");
        });
        api.claimFree("private");
    }
}
