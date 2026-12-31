package pw.idrug.home;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;
import static org.robolectric.Shadows.shadowOf;

import android.content.pm.ApplicationInfo;
import android.content.res.Configuration;
import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkInfo;
import android.net.RouteInfo;
import android.os.Looper;
import android.text.method.PasswordTransformationMethod;
import android.view.View;
import android.view.ViewGroup;
import android.view.WindowManager;
import android.widget.EditText;
import android.widget.TextView;

import com.google.android.material.textfield.TextInputEditText;

import org.junit.After;
import org.junit.Before;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.Robolectric;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.android.controller.ActivityController;
import org.robolectric.annotation.Config;
import org.robolectric.annotation.Implementation;
import org.robolectric.annotation.Implements;
import org.robolectric.shadows.ShadowNetworkCapabilities;
import org.robolectric.shadows.ShadowNetworkInfo;

import java.net.InetAddress;
import java.util.ArrayList;
import java.util.List;

@RunWith(RobolectricTestRunner.class)
@Config(qualifiers = "port-notnight", shadows = MainActivityTest.BridgeGuard.class,
        instrumentedPackages = "bridge")
public class MainActivityTest {
    private static volatile boolean bridgeStarted;

    // Fail at the first use of the Go bridge, before its initializer loads libgojni.
    @Implements(className = "bridge.Bridge", isInAndroidSdk = false)
    public static class BridgeGuard {
        @Implementation
        protected static void __staticInitializer__() {
            bridgeStarted = true;
            throw new AssertionError("Unexpected JNI initialization before router confirmation");
        }
    }

    @Before public void disconnect() {
        ConnectivityManager cm = RuntimeEnvironment.getApplication().getSystemService(ConnectivityManager.class);
        shadowOf(cm).setActiveNetworkInfo(null);
        shadowOf(cm).clearAllNetworks();
        assertNull(cm.getActiveNetwork());
    }

    @After public void noNativeCalls() {
        assertFalse("The installer tried to initialize JNI", bridgeStarted);
    }

    @Test public void stockHelpNeverAttemptsLoginOrFlash() throws Exception {
        connectWifi();
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            assertTrue(text(automatic(activity), "У меня заводская прошивка Cudy").performClick());
            shadowOf(Looper.getMainLooper()).idle();
            var dialog = org.robolectric.shadows.ShadowDialog.getLatestDialog();
            assertTrue(dialog.isShowing());
            assertNull(shadowOf(activity).getNextStartedActivity());
            assertFalse(bridgeStarted);
            dialog.cancel();
        }
    }

    @Test public void coldStartSkipsRemovedDemo() {
        var nav = RuntimeEnvironment.getApplication().getSharedPreferences("navigation", 0);
        nav.edit().putString("target","demo").commit();
        try (var controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            var intent = shadowOf(activity).getNextStartedActivity();
            assertNull(intent);
            assertFalse(nav.contains("target"));
            controller.pause().stop().start().resume();
            assertNull(shadowOf(activity).getNextStartedActivity());
            assertFalse(bridgeStarted);
        } finally { nav.edit().clear().commit(); }
    }

    @Test @Config(qualifiers = "w360dp-h740dp-port-notnight-xhdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    public void disconnectedPhoneShowsWifiInstructionsAndIndependentAccount() throws Exception {
        try (ActivityController<MainActivity> controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            List<TextView> screen = automatic(activity);
            assertTrue(text(screen, "Настройки Wi-Fi").isEnabled());
            assertTrue(screen.stream().anyMatch(v -> !v.isClickable() && v.getText().toString().contains("Wi-Fi")));
            preview(activity, "-offline");
            TextView account = text(screen, "Профиль iDrug");
            assertTrue(account.getGlobalVisibleRect(new android.graphics.Rect()));
            assertTrue(account.performClick());
            var intent = shadowOf(activity).getNextStartedActivity();
            assertNotNull(intent);
            assertEquals(AccountActivity.class.getName(), intent.getComponent().getClassName());
            assertTrue(intent.getBooleanExtra("accountOnly", false));
            assertEquals(java.util.Set.of("accountOnly"), intent.getExtras().keySet());
        }
    }

    @Test public void routerSetupRequiresRealWifi() {
        try (ActivityController<MainActivity> controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            List<TextView> screen = automatic(activity);
            text(screen, "Мои роутеры");
            View card = text(screen, "Cudy WR3000S");
            while (!(card instanceof RouterCard)) card = (View) card.getParent();
            assertTrue(card.isFocusable());
            assertTrue(card.performClick());
            android.content.Intent intent = shadowOf(activity).getNextStartedActivity();
            assertNotNull(intent);
            assertEquals(android.provider.Settings.ACTION_WIFI_SETTINGS, intent.getAction());
            assertFalse(screen.stream().anyMatch(v -> v.getText().toString().toLowerCase().contains("демо")));
        }
    }

    @Test @Config(qualifiers = "w412dp-h882dp-port-notnight-xhdpi")
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    public void routerPickerHasRoomForThePhotoAndActions() throws Exception {
        connectWifi();
        try (ActivityController<MainActivity> controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            preview(activity, "");
            List<TextView> screen = automatic(activity);
            assertEquals(1, text(screen, "Cudy WR3000S").getLineCount());
            assertTrue(text(screen, "Проверить роутер").isShown());
            assertTrue(text(screen, "Профиль iDrug").isShown());
            assertEquals(1, screen.stream().filter(v -> "Проверить роутер".contentEquals(v.getText())).count());
        }
    }

    static void preview(MainActivity activity, String suffix) throws java.io.IOException {
        shadowOf(Looper.getMainLooper()).idleFor(java.time.Duration.ofSeconds(1));
        String path = System.getenv("IDRUG_PICKER_PREVIEW");
        if (path == null || path.isBlank()) return;
        if (path.endsWith(".png")) path = path.substring(0, path.length() - 4);
        View root = activity.findViewById(android.R.id.content);
        android.graphics.Bitmap image = android.graphics.Bitmap.createBitmap(
                root.getWidth(), root.getHeight(), android.graphics.Bitmap.Config.ARGB_8888);
        image.eraseColor(activity.getColor(R.color.background));
        root.draw(new android.graphics.Canvas(image));
        try (java.io.FileOutputStream file = new java.io.FileOutputStream(path + suffix + ".png")) {
            assertTrue(image.compress(android.graphics.Bitmap.CompressFormat.PNG, 100, file));
        } finally {
            image.recycle();
        }
    }

    @Test public void wifiGatewayIsDetectedWithoutStartingSsh() throws Exception {
        connectWifi();
        try (ActivityController<MainActivity> controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            assertGateway(automatic(controller.get()));
        }
    }

    @Test public void manualAddressAndPortCanBeReplacedByAutomaticGateway() throws Exception {
        connectWifi();
        try (ActivityController<MainActivity> controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            MainActivity activity = controller.get();
            assertTrue(text(automatic(activity), "Ввести вручную").performClick());
            List<TextView> manual = firstScreen(activity);
            assertEquals(2, manual.stream().filter(EditText.class::isInstance).count());
            TextInputEditText address = field(manual, "Адрес роутера");
            TextInputEditText port = field(manual, "Порт SSH");
            assertEquals("192.168.7.1", address.getText().toString());
            assertEquals("22", port.getText().toString());
            address.setText("192.168.7.2");
            port.setText("2222");
            assertEquals("192.168.7.2", address.getText().toString());
            assertEquals("2222", port.getText().toString());
            assertTrue(text(manual, "Найти автоматически").performClick());
            assertGateway(automatic(activity));
        }
    }

    @Test @Config(qualifiers = "port-night")
    public void installerSurvivesRotationInDarkMode() {
        try (ActivityController<MainActivity> controller = Robolectric.buildActivity(MainActivity.class).setup()) {
            automatic(controller.get());
            Configuration portrait = controller.get().getResources().getConfiguration();
            assertEquals(Configuration.ORIENTATION_PORTRAIT, portrait.orientation);
            assertEquals(Configuration.UI_MODE_NIGHT_YES, portrait.uiMode & Configuration.UI_MODE_NIGHT_MASK);
            Configuration landscape = new Configuration(portrait);
            landscape.orientation = Configuration.ORIENTATION_LANDSCAPE;
            landscape.screenWidthDp = portrait.screenHeightDp;
            landscape.screenHeightDp = portrait.screenWidthDp;
            controller.configurationChange(landscape);
            Configuration rotated = controller.get().getResources().getConfiguration();
            assertEquals(Configuration.ORIENTATION_LANDSCAPE, rotated.orientation);
            assertEquals(Configuration.UI_MODE_NIGHT_YES, rotated.uiMode & Configuration.UI_MODE_NIGHT_MASK);
            automatic(controller.get());
        }
    }

    @Test public void manifestDisablesBackupAndCleartext() {
        int flags = RuntimeEnvironment.getApplication().getApplicationInfo().flags;
        assertEquals(0, flags & ApplicationInfo.FLAG_ALLOW_BACKUP);
        assertEquals(0, flags & ApplicationInfo.FLAG_USES_CLEARTEXT_TRAFFIC);
    }

    @SuppressWarnings("deprecation")
    static void connectWifi() throws Exception {
        ConnectivityManager cm = RuntimeEnvironment.getApplication().getSystemService(ConnectivityManager.class);
        shadowOf(cm).setActiveNetworkInfo(ShadowNetworkInfo.newInstance(
                NetworkInfo.DetailedState.CONNECTED, ConnectivityManager.TYPE_WIFI, 0, true,
                NetworkInfo.State.CONNECTED));
        shadowOf(cm).setDefaultNetworkActive(true);
        Network wifi = cm.getActiveNetwork();
        assertNotNull(wifi);
        NetworkCapabilities capabilities = ShadowNetworkCapabilities.newInstance();
        shadowOf(capabilities).addTransportType(NetworkCapabilities.TRANSPORT_WIFI);
        shadowOf(capabilities).addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN);
        shadowOf(cm).setNetworkCapabilities(wifi, capabilities);
        LinkProperties link = new LinkProperties();
        link.setInterfaceName("wlan0");
        // Android's public SDK omits RouteInfo constructors. Use the runtime provided by Robolectric.
        RouteInfo route = RouteInfo.class.getConstructor(InetAddress.class)
                .newInstance(InetAddress.getByAddress(new byte[]{(byte) 192, (byte) 168, 7, 1}));
        assertTrue(route.isDefaultRoute());
        assertTrue(link.addRoute(route));
        shadowOf(cm).setLinkProperties(wifi, link);
    }

    private static void assertGateway(List<TextView> screen) {
        assertTrue(text(screen, "Проверить роутер").isEnabled());
        assertTrue(screen.stream().anyMatch(v -> v.getText().toString().contains("192.168.7.1")));
    }

    private static List<TextView> automatic(MainActivity activity) {
        List<TextView> screen = firstScreen(activity);
        assertTrue(text(screen, "Ввести вручную").isEnabled());
        assertFalse(screen.stream().anyMatch(EditText.class::isInstance));
        return screen;
    }

    private static List<TextView> firstScreen(MainActivity activity) {
        shadowOf(Looper.getMainLooper()).idle();
        assertTrue((activity.getWindow().getAttributes().flags & WindowManager.LayoutParams.FLAG_SECURE) != 0);
        List<TextView> screen = new ArrayList<>();
        collect(activity.findViewById(android.R.id.content), screen);
        assertTrue(screen.stream().anyMatch(v -> "Добавить роутер".contentEquals(v.getText())
                || "Мои роутеры".contentEquals(v.getText())));
        return screen;
    }

    static void collect(View view, List<TextView> screen) {
        if (view.getVisibility() != View.VISIBLE) return;
        if (view instanceof TextView text) screen.add(text);
        if (view instanceof ViewGroup group) {
            for (int i = 0; i < group.getChildCount(); i++) collect(group.getChildAt(i), screen);
        }
    }

    static TextView text(List<TextView> screen, String label) {
        return screen.stream().filter(v -> label.contentEquals(v.getText())).findFirst()
                .orElseThrow(() -> new AssertionError("Missing text: " + label));
    }

    private static TextInputEditText field(List<TextView> screen, String label) {
        TextInputEditText input = screen.stream().filter(TextInputEditText.class::isInstance)
                .map(TextInputEditText.class::cast).filter(v -> label.equals(String.valueOf(v.getHint())))
                .findFirst().orElseThrow(() -> new AssertionError("Missing field: " + label));
        assertFalse(input.getTransformationMethod() instanceof PasswordTransformationMethod);
        return input;
    }
}
