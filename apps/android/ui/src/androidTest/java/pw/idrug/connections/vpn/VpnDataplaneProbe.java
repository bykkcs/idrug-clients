package pw.idrug.connections.vpn;

import android.content.Context;
import android.net.ConnectivityManager;
import android.net.LinkProperties;
import android.net.Network;
import android.net.NetworkCapabilities;
import android.os.SystemClock;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.HttpURLConnection;
import java.net.Inet4Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.URL;
import java.net.URLConnection;
import java.nio.charset.StandardCharsets;
import java.util.List;
import javax.net.ssl.HttpsURLConnection;

/** Black-box probes that prove packets cross the VPN instead of trusting VALIDATED. */
final class VpnDataplaneProbe {
    private static final long POLL_INTERVAL_MS = 50L;
    private static final int IO_TIMEOUT_MS = 10_000;
    private static final String DEFAULT_HTTPS_PROBE =
            "https://www.cloudflare.com/cdn-cgi/trace";

    private VpnDataplaneProbe() {}

    static Network requireVpnNetwork(Context context, long timeoutMs, String stage)
            throws InterruptedException {
        final ConnectivityManager manager =
                context.getSystemService(ConnectivityManager.class);
        if (manager == null) {
            throw new AssertionError(stage + ": ConnectivityManager is unavailable");
        }

        final long deadline = SystemClock.elapsedRealtime() + timeoutMs;
        do {
            for (Network network : manager.getAllNetworks()) {
                final NetworkCapabilities caps = manager.getNetworkCapabilities(network);
                if (caps != null
                        && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
                        && caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) {
                    // Deliberately do not inspect NET_CAPABILITY_VALIDATED. Android can retain
                    // that bit while the userspace tunnel has already lost its dataplane.
                    return network;
                }
            }
            Thread.sleep(POLL_INTERVAL_MS);
        } while (SystemClock.elapsedRealtime() < deadline);

        throw new AssertionError(stage + ": no VPN network appeared within " + timeoutMs + " ms");
    }

    static void assertFirstDnsAndHttps(
            Context context,
            Network vpn,
            String httpsProbeUrl,
            long nonce,
            String stage) throws Exception {
        // Each method performs exactly one network attempt. Retrying here would hide the
        // production regression where only the second packet works after a server switch.
        assertFirstDnsPacket(context, vpn, nonce, stage);
        assertFirstHttpsRequest(vpn, httpsProbeUrl, nonce, stage);
    }

    static void assertFirstDnsAndHttps(Context context, Network vpn, long nonce, String stage)
            throws Exception {
        assertFirstDnsAndHttps(context, vpn, DEFAULT_HTTPS_PROBE, nonce, stage);
    }

    static void awaitVpnGone(Context context, long timeoutMs, String stage)
            throws InterruptedException {
        final ConnectivityManager manager =
                context.getSystemService(ConnectivityManager.class);
        if (manager == null) {
            throw new AssertionError(stage + ": ConnectivityManager is unavailable");
        }

        final long deadline = SystemClock.elapsedRealtime() + timeoutMs;
        do {
            if (!hasVpnTransport(manager)) return;
            Thread.sleep(POLL_INTERVAL_MS);
        } while (SystemClock.elapsedRealtime() < deadline);

        throw new AssertionError(stage + ": VPN transport remained after STOP for "
                + timeoutMs + " ms");
    }

    private static void assertFirstDnsPacket(
            Context context, Network vpn, long nonce, String stage) throws Exception {
        final ConnectivityManager manager =
                context.getSystemService(ConnectivityManager.class);
        final LinkProperties properties = manager != null
                ? manager.getLinkProperties(vpn)
                : null;
        final InetAddress dnsServer = firstIpv4Dns(properties);
        if (dnsServer == null) {
            throw new AssertionError(stage + ": VPN exposes no IPv4 DNS server");
        }

        final int transactionId = (int) (nonce & 0xffffL);
        final byte[] query = buildDnsQuery(
                "idrug-" + Long.toUnsignedString(nonce) + ".invalid",
                transactionId);
        final byte[] response = new byte[1_500];

        try (DatagramSocket socket = new DatagramSocket(null)) {
            socket.setSoTimeout(IO_TIMEOUT_MS);
            socket.bind(new InetSocketAddress(0));
            vpn.bindSocket(socket);
            socket.send(new DatagramPacket(
                    query,
                    query.length,
                    new InetSocketAddress(dnsServer, 53)));

            final DatagramPacket packet = new DatagramPacket(response, response.length);
            socket.receive(packet);
            if (packet.getLength() < 12) {
                throw new AssertionError(stage + ": first DNS response is truncated");
            }
            final int responseId = ((response[0] & 0xff) << 8) | (response[1] & 0xff);
            final boolean isResponse = (response[2] & 0x80) != 0;
            if (responseId != transactionId || !isResponse) {
                throw new AssertionError(stage + ": first DNS response does not match request");
            }
        } catch (IOException error) {
            throw new AssertionError(stage + ": first DNS packet failed", error);
        }
    }

    private static void assertFirstHttpsRequest(
            Network vpn, String probeUrl, long nonce, String stage) throws Exception {
        final URL url = appendNonce(probeUrl, nonce);
        final URLConnection rawConnection = vpn.openConnection(url);
        if (!(rawConnection instanceof HttpsURLConnection)) {
            throw new AssertionError(stage + ": probe URL is not HTTPS: " + probeUrl);
        }

        final HttpURLConnection connection = (HttpURLConnection) rawConnection;
        connection.setConnectTimeout(IO_TIMEOUT_MS);
        connection.setReadTimeout(IO_TIMEOUT_MS);
        connection.setUseCaches(false);
        connection.setInstanceFollowRedirects(false);
        connection.setRequestProperty("Cache-Control", "no-store");
        connection.setRequestProperty("Connection", "close");
        try {
            final int responseCode = connection.getResponseCode();
            if (responseCode < 100 || responseCode > 599) {
                throw new AssertionError(stage + ": invalid HTTPS response " + responseCode);
            }
        } catch (IOException error) {
            throw new AssertionError(stage + ": first HTTPS request failed", error);
        } finally {
            connection.disconnect();
        }
    }

    private static boolean hasVpnTransport(ConnectivityManager manager) {
        for (Network network : manager.getAllNetworks()) {
            final NetworkCapabilities caps = manager.getNetworkCapabilities(network);
            if (caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)) return true;
        }
        return false;
    }

    private static InetAddress firstIpv4Dns(LinkProperties properties) {
        if (properties == null) return null;
        final List<InetAddress> servers = properties.getDnsServers();
        for (InetAddress server : servers) {
            if (server instanceof Inet4Address) return server;
        }
        return null;
    }

    private static URL appendNonce(String probeUrl, long nonce) throws Exception {
        final String separator = probeUrl.contains("?") ? "&" : "?";
        return new URL(probeUrl + separator + "idrug_probe=" + Long.toUnsignedString(nonce));
    }

    private static byte[] buildDnsQuery(String hostname, int transactionId) throws IOException {
        final ByteArrayOutputStream output = new ByteArrayOutputStream();
        output.write((transactionId >>> 8) & 0xff);
        output.write(transactionId & 0xff);
        output.write(0x01); // recursion desired
        output.write(0x00);
        output.write(0x00);
        output.write(0x01); // one question
        output.write(new byte[6]); // answer, authority and additional counts

        for (String label : hostname.split("\\.")) {
            final byte[] bytes = label.getBytes(StandardCharsets.US_ASCII);
            if (bytes.length == 0 || bytes.length > 63) {
                throw new IllegalArgumentException("Invalid DNS label: " + label);
            }
            output.write(bytes.length);
            output.write(bytes);
        }
        output.write(0x00);
        output.write(0x00);
        output.write(0x01); // A
        output.write(0x00);
        output.write(0x01); // IN
        return output.toByteArray();
    }
}
