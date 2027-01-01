package pw.idrug.home;

import static org.junit.Assert.*;
import static org.robolectric.Shadows.shadowOf;
import static pw.idrug.home.MainActivityTest.*;

import android.content.Context;
import android.content.Intent;
import android.net.ConnectivityManager;
import android.net.Network;
import android.os.Looper;
import android.text.method.PasswordTransformationMethod;
import android.widget.EditText;
import android.widget.TextView;

import bridge.Panel;
import bridge.Report;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.CopyOnWriteArrayList;
import org.json.JSONObject;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.Robolectric;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.android.controller.ActivityController;
import org.robolectric.annotation.Config;
import org.robolectric.annotation.Implementation;
import org.robolectric.annotation.Implements;

@RunWith(RobolectricTestRunner.class)
@Config(shadows = {InstallerTest.Ssh.class, InstallerTest.Board.class, InstallerTest.Download.class,
        InstallerTest.Keys.class, InstallerTest.LocalPanel.class, InstallerTest.Engine.class}, instrumentedPackages = "bridge")
public class InstallerTest {
    private static final String UNSUPPORTED = "Для установки нужен Cudy WR3000S v1";
    private static final List<String> calls = new CopyOnWriteArrayList<>();
    private static int ownerReads;
    private static String installedVersion;
    private static boolean supported, hasLuci, needsEngine, badArchive, remembered, installed;

    @Before public void freshRouter() {
        calls.clear();
        ownerReads = 0;
        installedVersion = "0.13.0";
        supported = hasLuci = true;
        needsEngine = badArchive = remembered = installed = false;
    }

    @Implements(className = "bridge.Bridge", isInAndroidSdk = false)
    public static class Ssh {
        @Implementation protected static void __staticInitializer__() {}
        @Implementation protected static String probe(String address, long port) {
            assertEquals("192.168.7.1", address);
            assertEquals(22, port);
            return "SHA256:fixture";
        }
        @Implementation protected static Report inspect(String address, long port, String fp, String password) {
            calls.add("inspect");
            assertEquals("SHA256:fixture", fp);
            assertEquals("test-only", password);
            return new Report();
        }
        @Implementation protected static String recover(String address, long port, String fp, String password, String digest) {
            calls.add("recover");
            return "fixture-tls";
        }
        @Implementation protected static String upgrade(String address, long port, String fp, String password,
                String digest, String sha, byte[] pkg) {
            calls.add("upgrade");
            assertEquals("192.168.7.1", address);
            assertEquals(22,port);
            assertEquals("SHA256:fixture",fp);
            assertEquals("test-only",password);
            assertEquals("fixture-digest",digest);
            assertArrayEquals(new byte[]{1},pkg);
            assertEquals(ReleaseApi.sha(pkg),sha);
            return "fixture-tls";
        }
        @Implementation protected static String install(String address, long port, String fp, String password,
                String board, String version, String manager, boolean luci, String digest, byte[] pkg, byte[] pem) {
            calls.add("install");
            assertEquals("192.168.7.1", address);
            assertEquals(22, port);
            assertEquals("SHA256:fixture", fp);
            assertEquals("test-only", password);
            assertEquals(ReleaseApi.BOARD, board);
            assertEquals("25.12.7", version);
            assertEquals("apk", manager);
            assertFalse("Quick install must not add LuCI", luci);
            assertEquals("fixture-digest", digest);
            assertArrayEquals(new byte[]{1}, pkg);
            assertArrayEquals(new byte[]{2}, pem);
            return "fixture-tls";
        }
        @Implementation protected static String installWithEngine(String address, long port, String fp, String password,
                String board, String version, String manager, boolean luci, String digest,
                byte[] pkg, byte[] pem, byte[] archive) {
            calls.add("with engine");
            assertArrayEquals(new byte[]{3}, archive);
            return install(address, port, fp, password, board, version, manager, luci, digest, pkg, pem);
        }
        @Implementation protected static Panel openPanel(String host, String tls, String key) {
            assertEquals("192.168.7.1", host);
            assertEquals("fixture-tls", tls);
            assertEquals("fixture-key", key);
            return new Panel();
        }
    }

    @Implements(className = "bridge.Panel", isInAndroidSdk = false)
    public static class LocalPanel {
        @Implementation protected static void __staticInitializer__() {}
        @Implementation protected void __constructor__() {}
        @Implementation protected String request(String method, String path, String body) throws Exception {
            if (path.equals("/api/v1/snapshot")) {
                calls.add("version");
                assertEquals("GET",method);
                JSONObject system = new JSONObject().put("panelVersion", installedVersion)
                        .put("board",ReleaseApi.BOARD).put("release","24.10.5");
                return new JSONObject().put("status",200)
                        .put("body",new JSONObject().put("system",system).toString()).toString();
            }
            calls.add("read plan");
            assertEquals("GET", method);
            assertEquals("/api/v1/plan", path);
            assertEquals("", body);
            JSONObject plan = new JSONObject().put("version", 1).put("config", new JSONObject());
            return new JSONObject().put("status", 200).put("body", plan.toString()).toString();
        }
        @Implementation protected void close() { calls.add("close"); }
    }

    // Replace both external boundaries. No HTTP, JNI or AndroidKeyStore writes.
    @Implements(value = ReleaseApi.class, isInAndroidSdk = false)
    public static class Download {
        @Implementation protected static ReleaseApi open(Context app) throws java.io.IOException {
            calls.add("download");
            return new ReleaseApi("", (file, max) -> { throw new AssertionError(file); });
        }
        @Implementation protected void __constructor__(String pin, ReleaseApi.Source source) {}
        @Implementation protected ReleaseApi.Packages packages(String board, String manager) {
            assertEquals(ReleaseApi.BOARD, board);
            assertEquals(installed ? "opkg" : "apk", manager);
            return new ReleaseApi.Packages(new byte[]{1}, new byte[]{2});
        }
    }

    @Implements(value = OwnerStore.class, isInAndroidSdk = false)
    public static class Keys {
        @Implementation protected String latest() { return remembered ? "SHA256:fixture" : null; }
        @Implementation protected String host(String fp) { return installed ? "192.168.7.1" : null; }
        @Implementation protected String tls(String fp) { return installed ? "fixture-tls" : null; }
        @Implementation protected String prepare(String fp) {
            calls.add("prepare");
            assertEquals("SHA256:fixture", fp);
            return "fixture-digest";
        }
        @Implementation protected void finish(String fp, String host, String tls) {
            calls.add("finish");
            assertEquals("SHA256:fixture", fp);
            assertEquals("192.168.7.1", host);
            assertEquals("fixture-tls", tls);
        }
        @Implementation protected void finish(String fp,String host,String tls,String board,boolean image) {
            assertEquals(ReleaseApi.BOARD,board);
            assertFalse(image);
            finish(fp,host,tls);
        }
        @Implementation protected String board(String fp) {return ReleaseApi.BOARD;}
        @Implementation protected boolean isImage(String fp) {return false;}
        @Implementation protected boolean canOpen(String fp,boolean bench) {return fp!=null;}
        @Implementation protected String reveal(String fp) { ownerReads++; return "fixture-key"; }
    }

    @Implements(value = EngineRelease.class, isInAndroidSdk = false)
    public static class Engine {
        @Implementation protected static byte[] download() throws java.io.IOException {
            calls.add("engine");
            if (badArchive) throw new java.io.IOException("Не удалось проверить движок.");
            return new byte[]{3};
        }
    }

    @Implements(className = "bridge.Report", isInAndroidSdk = false)
    public static class Board {
        @Implementation protected static void __staticInitializer__() {}
        @Implementation protected void __constructor__() {}
        @Implementation protected String getImageBoard() {return "";}
        @Implementation protected String getModel() { return supported ? "Cudy WR3000S v1" : "Cudy WR3000 v1"; }
        @Implementation protected String getBoard() { return supported ? ReleaseApi.BOARD : "cudy,wr3000-v1"; }
        @Implementation protected String getVersion() { return installed ? "24.10.5" : "25.12.7"; }
        @Implementation protected String getManager() { return installed ? "opkg" : "apk"; }
        @Implementation protected boolean getLuci() { return hasLuci; }
        @Implementation protected boolean getNeedsEngine() { return needsEngine; }
        @Implementation protected boolean getInstalled() { return installed; }
        @Implementation protected boolean getOwner() { return installed; }
        @Implementation protected String getLan() { return "192.168.7.1"; }
        @Implementation protected long getFree() { return (needsEngine ? 64 : 18) * 1024; }
        @Implementation protected long getTmp() { return (needsEngine ? 96 : 10) * 1024; }
        @Implementation protected void check(String host, boolean luci) {
            calls.add("check");
            assertEquals("192.168.7.1", host);
            assertFalse(luci);
            if (!supported) throw new IllegalStateException(UNSUPPORTED);
        }
    }

    private static List<TextView> await(MainActivity activity, String label) throws InterruptedException {
        List<TextView> views = new ArrayList<>();
        for (int i = 0; i < 300; i++) {
            shadowOf(Looper.getMainLooper()).idle();
            views.clear();
            collect(activity.findViewById(android.R.id.content), views);
            if (views.stream().anyMatch(v -> label.contentEquals(v.getText()))) return views;
            Thread.sleep(10);
        }
        throw new AssertionError("Missing installer screen: " + label);
    }

    private static EditText password(List<TextView> views) {
        EditText field = (EditText) views.stream().filter(EditText.class::isInstance).findFirst().orElseThrow();
        assertTrue(field.getTransformationMethod() instanceof PasswordTransformationMethod);
        assertFalse(field.isSaveEnabled());
        return field;
    }

    private static void review(MainActivity activity) throws Exception {
        activity.selectRouter(ReleaseApi.BOARD,false);
        text(await(activity, "Проверить роутер"), "Проверить роутер").performClick();
        List<TextView> login = await(activity, "Вход в OpenWrt");
        password(login).setText("test-only");
        text(login, "Сначала проверить").performClick();
        await(activity, "Сначала подтвердите отпечаток SSH.");
        text(login, "Это ключ моего роутера").performClick();
        text(login, "Сначала проверить").performClick();
        assertEquals(0, password(login).length());
        List<TextView> review = await(activity, "Установить iDrug Home");
        assertTrue(text(review, "Установить iDrug Home").isEnabled());
        assertNotNull(text(review, "Cudy WR3000S v1"));
    }

    private static void quickInstall(MainActivity activity) throws Exception {
        activity.selectRouter(ReleaseApi.BOARD,false);
        text(await(activity, "Проверить роутер"), "Проверить роутер").performClick();
        List<TextView> login = await(activity, "Вход в OpenWrt");
        assertTrue(login.stream().map(v -> v.getText().toString()).anyMatch(s ->
                s.contains("GitHub") && s.contains("1.12.17-extended-1.5.3") && s.contains("15,5 МиБ") && s.contains("SHA-256")));
        assertNotNull(text(login, "Исходный код и лицензия"));
        password(login).setText("test-only");
        text(login, "Это ключ моего роутера").performClick();
        assertTrue(text(login, "Установить iDrug Home").performClick());
        assertEquals(0, password(login).length());
    }

    @Test @Config(qualifiers = "w392dp-h824dp-port-notnight-xhdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    public void savedRouterHasOnePanelEntryAndKeepsItsKeyPrivate() throws Exception {
        installed = remembered = true;
        connectWifi();
        android.os.Bundle state = new android.os.Bundle();
        state.putBoolean("switching", true);
        try (var controller = Robolectric.buildActivity(MainActivity.class).create(state).start().resume().visible()) {
            MainActivity activity = controller.get();
            var screen = await(activity, "Открыть панель");
            preview(activity, "-saved");
            assertEquals(1, screen.stream().filter(v -> "Открыть панель".contentEquals(v.getText())).count());
            assertNotNull(text(screen, "Профиль iDrug"));
            assertFalse(screen.stream().anyMatch(v -> "Показать ключ панели".contentEquals(v.getText())));
            assertTrue(text(screen, "Доступ через браузер").performClick());
            shadowOf(Looper.getMainLooper()).idle();
            var dialog = org.robolectric.shadows.ShadowDialog.getLatestDialog();
            assertTrue(dialog.isShowing());
            assertNull(shadowOf(activity).getNextStartedActivity());
            dialog.cancel();
            assertTrue(text(screen, "Дополнительно").performClick());
            var expanded = await(activity, "Показать ключ панели");
            preview(activity, "-expanded");
            assertNotNull(text(expanded, "Проверить подключение"));
            assertNotNull(text(expanded, "Другой роутер"));
            assertFalse(expanded.stream().anyMatch(v -> v.getText().toString().contains("fixture-key")));
            assertTrue(text(expanded, "Свернуть").performClick());
            assertEquals(0, ownerReads);
            assertTrue(calls.isEmpty());
            java.util.ArrayList<android.view.View> back = new java.util.ArrayList<>();
            activity.findViewById(android.R.id.content).findViewsWithText(back, "Вернуться в панель",
                    android.view.View.FIND_VIEWS_WITH_CONTENT_DESCRIPTION);
            assertEquals(1, back.size());
            assertTrue(back.get(0).performClick());
            Intent intent = shadowOf(activity).getNextStartedActivity();
            assertNotNull(intent);
            assertEquals(PanelActivity.class.getName(), intent.getComponent().getClassName());
            assertEquals("SHA256:fixture", intent.getStringExtra("router"));
            assertEquals(java.util.Set.of("router"), intent.getExtras().keySet());
        }
    }

    @Test public void savedRouterAccountWorksWithoutWifiAndDoesNotPassTheRouter() throws Exception {
        installed = remembered = true;
        ConnectivityManager cm = org.robolectric.RuntimeEnvironment.getApplication().getSystemService(ConnectivityManager.class);
        shadowOf(cm).setActiveNetworkInfo(null);
        shadowOf(cm).clearAllNetworks();
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            var screen = await(activity, "Настройки Wi-Fi");
            assertTrue(text(screen, "Профиль iDrug").performClick());
            Intent intent = shadowOf(activity).getNextStartedActivity();
            assertNotNull(intent);
            assertEquals(AccountActivity.class.getName(), intent.getComponent().getClassName());
            assertTrue(intent.getBooleanExtra("accountOnly", false));
            assertEquals(java.util.Set.of("accountOnly"), intent.getExtras().keySet());
            assertEquals(0, ownerReads);
            assertTrue(calls.isEmpty());
        }
    }

    @Test public void pairedRouterNeedsFreshConsentBeforeTheVerifiedUpgrade() throws Exception {
        installed = remembered = true;
        installedVersion = "0.14.0";
        connectWifi();
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            text(await(activity, "Проверить обновления"), "Проверить обновления").performClick();
            var screen = await(activity, "Обновить по SSH");
            assertNotNull(text(screen, "0.14.0 → 0.18.0  ·  192.168.7.1"));
            text(screen, "Обновить по SSH").performClick();
            await(activity, "Подтвердите обновление роутера.");
            assertEquals(List.of("version","close"),calls);
            text(screen, "Подтверждаю обновление этого роутера").performClick();
            password(screen).setText("test-only");
            text(screen, "Обновить по SSH").performClick();
            await(activity, "Мои роутеры");
            assertEquals(List.of("version","close","download","prepare","upgrade","read plan","close"),calls);
        }
    }

    @Test public void telegramPatchCanUpgradeToTheLoadFix() throws Exception {
        installed = remembered = true;
        installedVersion = "0.14.1";
        connectWifi();
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            text(await(activity, "Проверить обновления"), "Проверить обновления").performClick();
            var screen = await(activity, "Обновить по SSH");
            assertNotNull(text(screen, "0.14.1 → 0.18.0  ·  192.168.7.1"));
            assertEquals(List.of("version","close"), calls);
        }
    }

    @Test public void geoReleaseCanUpgradeToSelectedServices() throws Exception {
        installed = remembered = true;
        installedVersion = "0.16.0";
        connectWifi();
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            text(await(activity, "Проверить обновления"), "Проверить обновления").performClick();
            var screen = await(activity, "Обновить по SSH");
            assertNotNull(text(screen, "0.16.0 → 0.18.0  ·  192.168.7.1"));
            assertEquals(List.of("version","close"), calls);
        }
    }

    @Test public void selectedServicesCanUpgradeToDashboard() throws Exception {
        installed = remembered = true;
        installedVersion = "0.16.1";
        connectWifi();
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            text(await(activity, "Проверить обновления"), "Проверить обновления").performClick();
            var screen = await(activity, "Обновить по SSH");
            assertNotNull(text(screen, "0.16.1 → 0.18.0  ·  192.168.7.1"));
            assertEquals(List.of("version","close"), calls);
        }
    }

    @Test public void dashboardCanUpgradeToNative() throws Exception {
        installed = remembered = true;
        installedVersion = "0.17.0";
        connectWifi();
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            text(await(activity, "Проверить обновления"), "Проверить обновления").performClick();
            var screen = await(activity, "Обновить по SSH");
            assertNotNull(text(screen, "0.17.0 → 0.18.0  ·  192.168.7.1"));
            assertEquals(List.of("version","close"), calls);
        }
    }

    @Test public void inspectingAnExistingPanelDoesNotUpgradeItAutomatically() throws Exception {
        installed = true;
        connectWifi();
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            quickInstall(activity);
            var screen = await(activity, "Обновить по SSH");
            assertNotNull(text(screen, "0.13.0 → 0.18.0  ·  192.168.7.1"));
            assertEquals(0,password(screen).length());
            text(screen, "Отмена").performClick();
            await(activity, "Мои роутеры");
            assertEquals(List.of("inspect","prepare","recover","finish","version","close"),calls);
        }
    }

    @Test public void freshOpenWrtGetsTheEngineOnlyAfterConsent() throws Exception {
        needsEngine = true;
        connectWifi();
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            review(activity);
            List<TextView> screen = await(activity, "Исходный код и лицензия");
            assertTrue(screen.stream().anyMatch(v -> v.getText().toString().contains("На роутере нет совместимого движка")));
            assertFalse(calls.contains("engine"));
            int before = calls.size();
            text(screen, "Установить iDrug Home").performClick();
            await(activity, "Панель установлена");
            assertEquals(List.of("download", "engine", "prepare", "with engine", "install", "finish",
                    "read plan", "close"), calls.subList(before, calls.size()));
        }
    }

    @Test public void rejectedEngineNeverReachesTheRouterOrTheKeyStore() throws Exception {
        needsEngine = badArchive = true;
        connectWifi();
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            quickInstall(activity);
            await(activity, "Установка не началась");
            assertEquals(List.of("inspect", "check", "download", "engine"), calls);
            assertNull(shadowOf(activity).getNextStartedActivity());
        }
    }

    @Test public void oneTapAfterLoginInstallsOnlyHomeAndVerifiesPanel() throws Exception {
        hasLuci = false;
        connectWifi();
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            quickInstall(activity);
            await(activity, "Панель установлена");
            assertEquals(List.of("inspect", "check", "download", "prepare", "install", "finish",
                    "read plan", "close"), calls);
            Intent panel = shadowOf(activity).getNextStartedActivity();
            assertNotNull(panel);
            assertEquals(PanelActivity.class.getName(), panel.getComponent().getClassName());
            assertEquals("SHA256:fixture", panel.getStringExtra("router"));
            assertTrue(panel.getBooleanExtra("setup", false));
            assertEquals(java.util.Set.of("router", "setup"), panel.getExtras().keySet());
            assertFalse(panel.hasExtra("demo"));
        }
    }

    @Test public void unsupportedRouterStopsBeforeDownloadOrOwnerCreation() throws Exception {
        supported = false;
        connectWifi();
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            quickInstall(activity);
            List<TextView> failure = await(activity, "Плата или ревизия не совпадает с выбранной моделью. Установка и привязка остановлены.");
            assertNotNull(text(failure, "Cudy WR3000 v1"));
            assertFalse(failure.stream().anyMatch(v -> v.getText().toString().startsWith("Установить")));
            assertTrue(text(failure, "К выбору модели").performClick());
            assertEquals(List.of("inspect"),calls);
            assertTrue(activity.getSharedPreferences("owners-v1", 0).getAll().isEmpty());
            assertNull(shadowOf(activity).getNextStartedActivity());
        }
    }

    @Test public void passwordExpiresWhileWaitingToInstall() throws Exception {
        connectWifi();
        try (ActivityController<MainActivity> controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            review(controller.get());
            shadowOf(Looper.getMainLooper()).idleFor(Duration.ofSeconds(121));
            assertEquals(0, password(await(controller.get(), "Вход в OpenWrt")).length());
        }
    }

    @Test public void returningFromBackgroundRequiresPasswordAgain() throws Exception {
        connectWifi();
        try (ActivityController<MainActivity> controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            review(controller.get());
            controller.pause().stop().restart().start().resume();
            assertEquals(0, password(await(controller.get(), "Вход в OpenWrt")).length());
        }
    }

    @Test public void unfinishedPasswordClearedWhenPhoneLocks() throws Exception {
        connectWifi();
        try (ActivityController<MainActivity> controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            controller.get().selectRouter(ReleaseApi.BOARD,false);
            text(await(controller.get(), "Проверить роутер"), "Проверить роутер").performClick();
            EditText field = password(await(controller.get(), "Вход в OpenWrt"));
            field.setText("test-only");
            field.setTransformationMethod(null);
            controller.pause().stop().restart().start().resume();
            assertEquals(0, password(await(controller.get(), "Вход в OpenWrt")).length());
        }
    }

    @Test public void networkLostBeforeConsentDiscardsTheReview() throws Exception {
        connectWifi();
        try (ActivityController<MainActivity> controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            review(activity);
            ConnectivityManager cm = activity.getSystemService(ConnectivityManager.class);
            Network network = cm.getActiveNetwork();
            shadowOf(cm).setActiveNetworkInfo(null);
            shadowOf(cm).clearAllNetworks();
            for (ConnectivityManager.NetworkCallback cb : shadowOf(cm).getNetworkCallbacks()) cb.onLost(network);
            List<TextView> start = await(activity, "Настройки Wi-Fi");
            assertFalse(start.stream().anyMatch(v -> v.getText().toString().startsWith("Установить")));
        }
    }

    @Test public void requireAReadablePlanBeforeSuccess() throws Exception {
        JSONObject plan = new JSONObject().put("version", 1).put("config", new JSONObject());
        JSONObject reply = new JSONObject().put("status", 200).put("body", plan.toString());
        assertTrue(MainActivity.validPlan(reply.toString()));
        assertFalse(MainActivity.validPlan(reply.put("status", 401).toString()));
        assertFalse(MainActivity.validPlan(reply.put("status", 200).put("body", "{}").toString()));
        assertFalse(MainActivity.validPlan(reply.put("body", "<html>").toString()));
        assertFalse(MainActivity.validPlan("bad response"));
    }
}
