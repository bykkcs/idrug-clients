# Quick Settings tile and latency review — 2026-09-21

Historical audit before implementation. Release 101 supersedes the tester section;
see RELEASE_101.md for the implemented HTTPS probes and remaining limitations.

## Tile changes

- Use non-active TileService mode: SystemUI asks for fresh state when the tile
  becomes visible, including after the app process was killed. Subscribe to
  broadcasts only during the listening window; no polling or background worker.
- Ignore queued render callbacks outside that window.
- Only CONNECTED lights the tile. CONNECTING remains cancellable; DISCONNECTING
  ignores taps but uses an inactive tile rather than STATE_UNAVAILABLE.
- Publish the controller state after pending-connect cleanup and completed
  disconnect. The earlier service IDLE broadcast could still be masked by the
  pending controller command, without a later event to correct the tile.
- A service ERROR takes precedence over a pending tile start.

Reference: https://developer.android.com/reference/android/service/quicksettings/TileService

### Device verification still required

1. Start/stop from the app while the shade is open and closed.
2. Start from the tile; stop from the notification during connection preparation.
3. Toggle rapidly; switch configuration while connected.
4. Deny/revoke VPN permission and test failed connection startup.
5. Close/reopen the shade after process death and after switching to another VPN.
6. Confirm on the affected handset that the tile remains present during shutdown.

Unit tests exercise policy only, not the OEM SystemUI lifecycle. No claim of
physical-device validation or a newly packaged APK/AAB is made by this change.

## Current tester: endpoint latency, not tunnel validation

Source: `engine/data/network/LatencyTester.kt`, called by
`home/LatencyTestCoordinator.kt`.

- Sends ICMP to the resolved server address. If that fails, tries a TCP connect
  to the configured port. Sockets are protected from the application's VPN.
- Batch results are shared per IP for ICMP, and per IP/port for TCP fallback.
- Does not perform proxy authentication, REALITY/TLS/VLESS or AmneziaWG handshake,
  follow the configured proxy chain, issue HTTP, or test TUN/DNS/routing rules.
- Therefore a reachable server with invalid credentials/transport can look good.
  An ICMP success does not even establish that the proxy port is open.
- The reported milliseconds are endpoint RTT/connect time, not throughput,
  application response time or successful packet delivery through the tunnel.

## Proposed follow-up (not implemented)

Keep endpoint ping cheap and clearly label it. Add an explicit on-demand
configuration check using the actual protocol engine and a small HTTPS request,
validated status/body, bounded timeout, no direct fallback and deterministic
cleanup. Keep it distinct from an active-tunnel diagnostic that verifies the
Android VPN network/TUN, DNS and routing with selected destinations. Do not
replace the user's active VPN to sweep configurations or run continuous probes.

A successful small request still does not prove every site/UDP flow works or
measure bandwidth. Avoid one universal green "working" indicator for all layers.
