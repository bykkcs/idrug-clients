# Battery and connection reliability plan

Historical 2.0.73 plan, superseded by [POWER_OPTIMIZATION_PLAN.md](POWER_OPTIMIZATION_PLAN.md).
The user rejected the added Doctor/failover/always-on features; do not reintroduce
them when working on power efficiency.

Scope: implement the requested battery controls, Connection Doctor/route inspector,
approved-backup failover, and Android always-on/lockdown support. Preserve the DNS
fixes and existing profile, per-app routing, and navigation behavior.

## Delivery sequence

1. Battery: time-limited diagnostic sessions; user-selectable subscription refresh
   intervals and low-battery deferral; inspect existing native timers; document a
   reproducible physical-device baseline without claiming unmeasured savings.
2. Connection Doctor: user-triggered, cancellable checks with validated website
   input, selected-network DNS, routing explanation, TCP/TLS/HTTP reachability,
   explicit direct/proxy distinctions, and a privacy-safe report for sharing.
3. Failover: off by default; only explicitly approved backups; repeated-failure
   threshold, cooldown, no switching while offline, bounded checks, cancellation
   on manual stop/change, and no silent routing-policy changes.
4. Always-on: restore the last valid profile after system start/process death;
   retain Android consent and system ownership; expose system VPN settings and
   lockdown/excluded-app warnings. Do not enable the user's Android switches.
5. Verify debug and release unit tests, native regressions where affected, lint,
   and release packaging. Sign with the existing release key and copy the APK to
   Windows Downloads. Physical-device battery, reboot, and network-transition
   checks are reported separately if no usable device is available.
6. Added user request: fix Quick Settings tile races, stale states, internal-ID
   subtitles, locked-device behavior, and interaction with always-on VPN.

## UI/state ownership

HomeActivity owns navigation, the shared snackbar, and the flexible app bar;
HomeViewModel owns application screen state and work. SettingsScreen's LazyColumn
owns scrolling and receives the existing scaffold padding/nested-scroll behavior.
New controls are behavioral additions requested by the user, not a redesign.
Connection Doctor stays in Settings with explicit Run/Cancel/Share actions;
opening it alone performs no network request. Existing FAB/menu, editor, and
predictive-back behavior remain unchanged.

## Safety decisions

- No background website history or packet-content recording.
- No disablement of certificate checks, DNS protection, or routing for battery gains.
- No unmeasured changes to transport keepalives or connection timeouts.
- No arbitrary-server failover and no repeated full-list latency scans.
- Secrets stay in existing app-private stores; exported reports omit credentials,
  subscription URLs, server addresses, and the tested website by default.

## Progress

- [x] Inspect existing power controls, service lifecycle, settings, and tests.
- [x] Battery controls and baseline checklist.
- [x] Connection Doctor and routing explanation.
- [x] Approved-backup failover.
- [x] Always-on/lockdown integration.
- [x] Quick Settings tile operation ownership and state fixes.
- [x] Regression checks and signed APK.

User guide and outstanding device checks: `RELIABILITY_FEATURES.md`.

## Delivery verification — 2026-09-11

- Final source: debug unit tests 237 total (4 release-only tests skipped), release
  unit tests 237 passed, no failures. `lintRelease`: 0 errors, 200 warnings.
- Final command: `./gradlew -I scripts/release-unit-tests.init.gradle
  :ui:testDebugUnitTest :ui:testReleaseUnitTest :ui:lintRelease :ui:assembleRelease
  --max-workers=2` — successful.
- `bash scripts/build-patched-xray.sh test` — successful, including the native
  authenticated diagnostic proxy/no-direct-fallback fixture and DNS regressions.
- Battery harness begin/finish dry runs passed without ADB commands or resets.
- Release 2.0.73 (92), package `pw.idrug.connections`, arm64-v8a, signed with the
  existing release key. APK v2/v3 signatures and 16 KB zip alignment verified;
  signing certificate matches the previously delivered 2.0.72 APK.
- Copied without overwriting the old APK to
  `C:\Users\bykk\Downloads\iDrugConnections-2.0.73-release.apk`; byte comparison
  with the signed build output passed.
- APK SHA-256:
  `64510f76e7d40e1aa146ca08f737be78d251cf4037d1bd4bf49fe4a909924513`.
- Device acceptance remains outstanding: no usable ADB connection, no physical
  tile/reboot/network-switch validation, and no measured battery-saving claim.
