# Reliability and battery controls — 2.0.73 (92)

Historical guide. Doctor, failover, always-on and timed diagnostic sessions were
removed in 2.0.74 at the user's request. Refresh/low-battery controls and the tile
fixes remain. See [POWER_OPTIMIZATION_PLAN.md](POWER_OPTIMIZATION_PLAN.md).

This release retains the 2.0.72 DNS/native routing fixes and adds the controls below.
The new controls are in Settings; the existing Connections layout is unchanged.

## Quick Settings tile

- A second tap during connection preparation cancels that attempt. Stop is sent
  immediately, and an older preparation job cannot overtake a newer app command.
- Pending operations survive Android rebinding the tile service. Connection,
  disconnection and error states are reflected in the tile; a stopping tile is
  temporarily unavailable.
- The subtitle uses the location name instead of an internal subscription ID.
- Locked-device taps request unlocking. Missing profiles or VPN consent open the
  app. With always-on active, tapping opens Android VPN settings.

## Battery controls

- Subscription refresh interval: 1, 6, 12 or 24 hours. The default remains one
  hour; a provider's longer interval is respected. Android may defer background
  work, so these are not exact-clock schedules.
- Low-battery deferral is enabled by default for automatic subscription updates.
  Manual refresh still works. Opening Connections refreshes only due external
  subscriptions, rather than fetching every subscription on each visit.
- Diagnostic recording stops after five minutes and does not resume after process
  death. Automatic expiry retains the in-memory report for export. Manually
  switching recording off or starting a new session clears the previous buffer.
- Existing screen-off notification sampling suppression is retained. No transport
  keepalive/timeout tuning or measured battery-saving claim is included.

## Connection Doctor

Connect an Xray profile, open Settings → Connection Doctor, enter a hostname or
HTTPS URL, then tap Run check. Cancel or leave Settings to stop an active check.

The checker discards URL paths, queries and fragments, and rejects credentials.
It queries A/AAAA records through the selected DNS provider using a separate,
authenticated loopback proxy inbound pinned to the VPN outbound. There is no
physical-network DNS fallback for those checks.

The website HTTPS HEAD check uses ordinary tunnel routing: a Direct rule can
therefore send it directly. Results include DNS, an ordered routing preview,
HTTP status and elapsed time; the shared report also includes TCP/TLS progress.
Certificate verification remains enabled; redirects are not followed.

This is not a browser packet trace. Fresh DNS, browser caches, ECH, browser DoH,
per-app exclusions, site-specific HEAD handling and later redirects can produce
different browser behavior. Unsupported route conditions are reported as unknown.
The report share action omits the tested website, returned IPs, subscription URLs,
profile credentials and raw exception messages. AmneziaWG is not yet supported by
Doctor.

## Approved-backup failover

Off by default. Select Approved backups, then enable Automatic backup server.
Only explicitly approved Xray profiles with the same server-managed routing mode
as the active profile can be used. Existing app-routing selections are preserved.

Checks run at approximately one-minute intervals only while the screen is on,
the VPN is running, the physical network is validated and an eligible backup
exists. Each check performs a bounded HTTPS/DNS round trip through the selected
provider and proxy. Screen-off, manual stop and connection changes cancel checks.

Switching requires three consecutive failed checks. There is a five-minute
cooldown and a limit of three attempts per manual connection. Already attempted
servers are not revisited in that session. A DNS-provider outage can be counted
as failed proxy health, so enabling this feature is a tradeoff, not a guarantee
that the server itself is faulty. Switching may interrupt sessions and change
the exit IP. No health polling or automatic switching occurs when the feature is
off; screen-off failover is intentionally not implemented in this release.

## Android always-on and lockdown

Connect successfully once, then use Settings → Always-on VPN and kill switch to
open Android VPN settings. Enable Always-on VPN and, if wanted, Block connections
without VPN there. The app does not turn these system switches on automatically.

System starts restore the last successful saved profile and applied app-routing
selection. Recovery stores a profile reference rather than another copy of its
secrets. Deleted/missing profiles fail explicitly instead of selecting an arbitrary
server. While Android owns always-on, app/tile controls lead to system settings;
the notification no longer offers Disconnect.

Android lockdown blocks excluded apps as well. It does not convert Smart-mode
direct outbounds into proxy outbounds; use Everything through VPN if all included
website traffic should go through the proxy. Force-stop, reboot, permission
revocation and OEM power management still need physical-device checks.

## Device acceptance checklist

1. Update the existing installation without uninstalling; confirm profiles survive.
2. Add/re-add the tile, connect, rapidly double-tap during preparation, stop, and
   repeat after leaving the app and after locking/unlocking the phone.
3. Repeat with no saved profiles, VPN consent revoked, and an unreachable server.
4. Run Doctor against a working and failing website in Smart and global mode;
   cancel a check, switch Wi-Fi/mobile data during one, and inspect the shared
   report for omissions before sharing.
5. Enable approved failover with test backups; simulate server failure while the
   physical internet remains available. Confirm app-routing policy is unchanged,
   the cooldown is respected, and screen-off does not keep probing.
6. Enable always-on after a successful connection, restart the phone, test
   lockdown/excluded apps, then disable always-on and confirm tile Stop works.
7. Compare repeatable battery runs using `scripts/BATTERY_PROFILING.md`. Keep
   diagnostics off for baseline runs and never compare different radio/thermal
   conditions as if they were app-only differences.

The automated checks cannot replace these device checks. No usable ADB device
was available during implementation; battery savings and OEM tile/reboot behavior
are not yet measured or verified.

Implementation follows the Android coroutine, Compose state, WorkManager,
networking, unit-testing, performance-observability and release skills. These
guided cancellation ownership, opt-in bounded work, shared UI state, redacted
reports and separate automated/device validation.

References: [Android VPN lifecycle and always-on](https://developer.android.com/develop/connectivity/vpn),
[Quick Settings tile lifecycle](https://developer.android.com/develop/ui/views/quicksettings-tiles).
