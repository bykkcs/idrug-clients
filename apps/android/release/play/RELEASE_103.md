# 2.0.84-alpha.6 / 103 — Automatic failover

## Changes

- Settings → Connection reliability: opt-in automatic failover and ordered reserves.
  Material 3 tonal groups, full-row switch/checkbox semantics, 48 dp icon actions,
  Russian/English text. Changes save immediately through HomeViewModel. Root navigation,
  flexible app bar, Settings LazyColumn, predictive back and shared snackbar are preserved;
  only the reserve picker sheet owns local transient state.
- Supported encrypted Xray and AmneziaWG configurations, including manual imports and
  external subscriptions. Reserves must be explicitly selected. Deleted entries are skipped.
- Two failed health samples before recovery. Verified HTTPS 204/empty body, no redirects,
  direct fallback or connection reuse. A second provider is hedged after 750 ms if needed;
  the losing request is cancelled. Routing preparation never downloads data during failover.
- Xray: dedicated loopback SOCKS inbound forced to the active proxy before DIRECT/user rules.
  Checks the active core's outbound and packet engine readiness, not an independent instance.
  This does NOT prove that every app/site or every TUN packet works.
- AmneziaWG: requests bind explicitly to Android's VPN Network; the app UID is included in
  AWG routing for this purpose. Other apps keep their selection. No second peer with the
  same private key is started. Endpoint DNS bootstrap uses the physical network.
  LAN-only AWG configs without a default route return unknown, not a false server failure,
  and are skipped as reserves BEFORE replacing the active Internet VPN interface.
- Checks every 20 seconds with the screen on / 60 seconds off; no timer with VPN/setting off,
  no wake lock. Android sleep can delay checks. Controller, settings and service tokens fence
  awaited results. Manual STOP/new connection wins. No controller lock during HTTP requests.
- Active app routing is retained across automatic switches. Duplicate TUN ownership retains
  VPN routes during engine replacement and failed attempts. A reserve is traffic-verified
  before the UI leaves automatic connecting state; selection follows the new configuration.
- Each candidate once per round; exhaustion backs off two minutes. Stable health is required
  to forget the incident. No automatic failback to the first entry.

## Verification

`scripts/verify-play-release.sh` runs JVM tests, full lint, signed artifact, signature and
native ELF alignment checks. A local test run is NOT device validation.

Final local results: 275 JVM tests passed (0 failures/errors/skips); full lint completed
with 0 errors and 209 warnings. Native Go race regression passed for libxray, xray,
controller and dns. Bundletool 1.18.3 validation passed. All six native libraries passed
alignment checks in both artifacts; APK 16 KB zip alignment and both production signatures
passed. Artifacts use versionCode 103 / versionName 2.0.84-alpha.6.

Required device cases: Xray→AWG→Xray, server blackout, both probe providers blocked,
Wi-Fi/mobile handover, screen-off, STOP mid-probe/switch, all reserves down, selected-app
routing, Russian/light/dark UI and 200% font scale.

Retaining the TUN protects currently routed apps during in-process engine transitions.
Process death or VPN permission revocation is outside this guarantee. This application
currently declares SUPPORTS_ALWAYS_ON=false and does NOT implement Android Always-on/lockdown;
do not suggest that the user can enable it in this build. Explicit app/LAN bypasses remain bypasses.
