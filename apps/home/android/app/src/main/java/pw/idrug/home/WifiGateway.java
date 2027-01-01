package pw.idrug.home;

import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.net.RouteInfo;
import android.os.Handler;

import java.net.Inet4Address;
import java.net.InetAddress;

/** Read the phone's Wi-Fi route. Never probe arbitrary LAN devices. */
final class WifiGateway {
    private final ConnectivityManager connectivity;
    private final Handler ui;
    private final Runnable changed;
    private boolean registered;

    WifiGateway(ConnectivityManager connectivity, Handler ui, Runnable changed) {
        this.connectivity = connectivity;
        this.ui = ui;
        this.changed = changed;
    }

    Network network() {
        Network active = connectivity.getActiveNetwork();
        if (active == null) return null;
        NetworkCapabilities caps = connectivity.getNetworkCapabilities(active);
        return caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)
                && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) ? active : null;
    }

    String address(Network network) {
        return network == null ? "" : select(connectivity.getLinkProperties(network));
    }

    static String select(LinkProperties link) {
        if (link == null) return "";
        String ip = "";
        for (RouteInfo route : link.getRoutes()) {
            InetAddress next = route.getGateway();
            if (!route.isDefaultRoute()
                    || !(next instanceof Inet4Address) || !next.isSiteLocalAddress()) continue;
            // Do not guess if the OS exposes different default gateways.
            if (!ip.isEmpty() && !ip.equals(next.getHostAddress())) return "";
            ip = next.getHostAddress();
        }
        return ip;
    }

    private final ConnectivityManager.NetworkCallback changes = new ConnectivityManager.NetworkCallback() {
        @Override public void onAvailable(Network network) { schedule(); }
        @Override public void onLost(Network network) { schedule(); }
        @Override public void onCapabilitiesChanged(Network network, NetworkCapabilities caps) { schedule(); }
        @Override public void onLinkPropertiesChanged(Network network, LinkProperties lp) { schedule(); }
    };

    // Coalesce route and capability updates. Read state after the callback returns.
    private void schedule() {
        if (!registered) return;
        ui.removeCallbacks(changed);
        ui.post(changed);
    }

    void observe() {
        if (registered) return;
        connectivity.registerDefaultNetworkCallback(changes, ui);
        registered = true;
        schedule();
    }

    void stop() {
        if (!registered) return;
        registered = false;
        connectivity.unregisterNetworkCallback(changes);
        ui.removeCallbacks(changed);
    }
}
