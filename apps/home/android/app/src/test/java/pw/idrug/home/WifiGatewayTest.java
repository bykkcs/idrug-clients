package pw.idrug.home;

import static org.junit.Assert.*;
import static org.robolectric.Shadows.shadowOf;

import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.NetworkInfo;
import android.net.RouteInfo;
import android.os.Handler;
import android.os.Looper;
import java.net.InetAddress;
import java.util.ArrayList;
import java.util.List;
import org.junit.Test;
import org.junit.runner.RunWith;
import org.robolectric.RobolectricTestRunner;
import org.robolectric.RuntimeEnvironment;
import org.robolectric.shadows.ShadowNetworkCapabilities;
import org.robolectric.shadows.ShadowNetworkInfo;

@RunWith(RobolectricTestRunner.class)
public class WifiGatewayTest {
    private static LinkProperties link(String ip) throws Exception {
        LinkProperties properties = new LinkProperties();
        properties.setInterfaceName("wlan0");
        RouteInfo route = RouteInfo.class.getConstructor(InetAddress.class).newInstance(InetAddress.getByName(ip));
        properties.addRoute(route);
        return properties;
    }

    @Test public void onlyPrivateIpv4GatewaysAreCandidates() throws Exception {
        assertEquals("", WifiGateway.select(null));
        assertEquals("", WifiGateway.select(new LinkProperties()));
        for (String invalid : List.of("127.0.0.1", "169.254.1.1", "2001:db8::1", "192.0.2.1", "172.32.0.1"))
            assertEquals(invalid, "", WifiGateway.select(link(invalid)));
        for (String valid : List.of("10.4.0.1", "172.16.0.254", "192.168.10.1"))
            assertEquals(valid, WifiGateway.select(link(valid)));
    }

    @SuppressWarnings("deprecation")
    @Test public void callbacksRefreshTheRouteAndAreReleasedOnStop() throws Exception {
        ConnectivityManager cm = RuntimeEnvironment.getApplication().getSystemService(ConnectivityManager.class);
        shadowOf(cm).setActiveNetworkInfo(ShadowNetworkInfo.newInstance(
                NetworkInfo.DetailedState.CONNECTED, ConnectivityManager.TYPE_WIFI, 0, true, NetworkInfo.State.CONNECTED));
        shadowOf(cm).setDefaultNetworkActive(true);
        Network active = cm.getActiveNetwork();
        NetworkCapabilities caps = ShadowNetworkCapabilities.newInstance();
        shadowOf(caps).addTransportType(NetworkCapabilities.TRANSPORT_WIFI);
        shadowOf(caps).addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN);
        shadowOf(cm).setNetworkCapabilities(active, caps);
        shadowOf(cm).setLinkProperties(active, link("192.168.1.1"));
        List<String> seen = new ArrayList<>();
        WifiGateway[] gateway = new WifiGateway[1];
        gateway[0] = new WifiGateway(cm, new Handler(Looper.getMainLooper()),
                () -> seen.add(gateway[0].address(gateway[0].network())));
        gateway[0].observe();
        shadowOf(Looper.getMainLooper()).idle();
        assertEquals(List.of("192.168.1.1"), seen);
        ConnectivityManager.NetworkCallback callback = shadowOf(cm).getNetworkCallbacks().iterator().next();
        LinkProperties updated = link("192.168.7.254");
        shadowOf(cm).setLinkProperties(active, updated);
        callback.onLinkPropertiesChanged(active, updated);
        callback.onCapabilitiesChanged(active, caps);
        shadowOf(Looper.getMainLooper()).idle();
        assertEquals(List.of("192.168.1.1", "192.168.7.254"), seen);
        shadowOf(caps).removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN);
        shadowOf(cm).setNetworkCapabilities(active, caps);
        callback.onCapabilitiesChanged(active, caps);
        shadowOf(Looper.getMainLooper()).idle();
        assertEquals("", seen.get(2));
        callback.onLost(active);
        gateway[0].stop();
        shadowOf(Looper.getMainLooper()).idle();
        assertEquals(3, seen.size());
        assertFalse(shadowOf(cm).getNetworkCallbacks().contains(callback));
    }
}
