# Power-focused revision after 2.0.73

## Scope

- Remove Connection Doctor, its diagnostic proxy listener, automatic backup-server failover, always-on recovery, and the newly added timed diagnostic UI/session.
- Keep existing manual diagnostic logging/export, DNS and TCP correctness fixes, Quick Settings tile cancellation/rebinding fixes, automatic subscription refresh and low-battery deferral. Do not remove profiles or previously delivered APKs.
- Replace the four permanent interval radio rows with one compact, accessible setting and an anchored choice menu. Preserve the current interval and provider minimums.
- Optimize native failure paths and timer work only where correctness can be covered by production-code host regressions. Avoid speculative TCP keepalive/window/timeout changes.
- Avoid duplicate work in optional live notifications and profile collection construction when supported by inspection/tests.

## UI ownership recorded before edits

1. HomeActivity/HomeShell own navigation and the shared scaffold, flexible app bar and snackbar host.
2. HomeViewModel owns persisted settings and scheduling side effects.
3. SettingsScreen owns its real LazyColumn scroll state; retain the existing nested-scroll connection.
4. The interval menu owns only local expanded/dismissed UI state; selected interval comes from the ViewModel.
5. Selection callbacks persist and reschedule updates; this revision must not alter other navigation, FAB, account or location layout contracts.

## Baseline and checks

- Source snapshot before this revision: `/tmp/idrug-power-baseline.M4v7PQ`; native targets must be added before editing.
- Native baseline already has no TCP timer for UDP-only traffic, separate fragment/ND6 maintenance, correct 64 KiB forwarding/backpressure, and conservative TCP keepalive defaults. These are not new savings.
- Investigate allocation/read-failure spinning in the native TUN loop, unnecessary TCP fast-timer work, and duplicate notification publications.
- Run sanitizer-backed native regressions, Kotlin unit tests, embedded-core routing/DNS tests, lint and the signed release build.
- Host callback/allocation/publication counts are not device battery measurements. A release-device idle/traffic/screen-off A/B run is still required before claiming battery-life improvement or comparison with other clients.

## Implemented

- Removed the rejected features, their jobs/storage readers and the extra authenticated HTTP proxy inbound, not just their settings rows. Existing saved profile data is untouched. Legacy preferences for removed features are no longer read.
- Restored the pre-feature, non-sticky VPN service contract and Android always-on opt-out. If always-on/“Block connections without VPN” was enabled in 2.0.73, turn those Android options off before installing this revision.
- Kept tile pending-operation ownership, immediate cancellation, command-generation checks, binder fallback, location subtitle and lock-screen handling.
- Kept 1/6/12/24-hour refresh choices and low-battery deferral. The interval is one setting row with a current-value label and selected-item menu. Only choosing a different interval persists/reschedules it. Manual refresh remains immediate; low-battery deferral affects subscription refresh, not the VPN.
- Split the native TCP timer: retain the original initial slow phase and subsequent 500ms retransmission/poll/keepalive/TIME_WAIT clock. Arm the 250ms fast clock after packet activity or deferred application ACK/FIN work; disarm after delayed ACK/FIN/refused-data work drains. Packet processing does not scan all TCP PCBs. UDP expiry, fragment and IPv6 maintenance remain independent.
- Added 10/20/40/80/100ms capped backoff for failed native TUN reads/packet allocations. Success resets backoff; normal packets add no sleep; stop prevents another retry. This prevents allocator/read-error spinning from starving the cooperative event loop.
- Unchanged optional live-speed notification content no longer rebuilds PendingIntents/notifications or republishes to Android. Foreground promotion always executes, changed content still publishes, and failed publications remain retryable. Sampling frequency and existing screen-off suppression are unchanged.
- Home refresh groups profiles once and updates only selection flags when fallback selection is needed. Each group's metadata is loaded once. Variants and routing/grouping semantics are preserved.

## Reproducible host evidence

| Check | Before | After |
| --- | --- | --- |
| Real pinned lwIP, 60 simulated idle TCP seconds | 240 timer deadlines, 120 slow ticks, 60 polls, 0 packets | 120 timer deadlines, same slow ticks/polls/packets |
| TUN allocation failure / EOF / invalid descriptor | 100,000 retries with zero yields before the test guard stops the loop | 13 yielding retries in the first simulated second; then a 100ms cap |
| 120 identical live-notification samples | Publication path called for each sample | 1 construction/publication callback |
| Home refresh grouping | 2 complete passes | 1 pass; fallback changes selection flags only |

The actual-stack timer integration runs against both current production source and the saved 2.0.73 source. Both preserve the first delayed ACK at 250ms, the tested two-tick retransmission at 750ms (initial phase included), allocation-failed FIN retry/success at 250/500ms, refused-data retries at 250/500/750ms and TIME_WAIT expiry.

```sh
bash scripts/test-hev-tcp.sh
bash scripts/test-hev-timer.sh
bash scripts/test-hev-read-failure.sh
bash scripts/test-hev-lwip-timer.sh
bash scripts/test-hev-lwip-timer.sh --baseline /tmp/idrug-power-baseline.M4v7PQ/ui/src/main/jni/hev-socks5-tunnel/src/hev-socks5-tunnel.c
bash scripts/build-patched-xray.sh test
./gradlew -I scripts/release-unit-tests.init.gradle :ui:testDebugUnitTest :ui:testReleaseUnitTest :ui:lintRelease :ui:assembleRelease --max-workers=2
```

All native host harnesses use AddressSanitizer and UndefinedBehaviorSanitizer. Timing is deterministic host time, not radio/CPU wake measurements or measured device energy. Actual battery life, saturated throughput, Android screen-off/network switching, accessibility/font-scale visuals and tile behavior still need device validation; no usable ADB device responded during this revision.

## Delivery verification — 2026-09-11

- Final combined debug/release tests, lint and APK build: successful, 12m 13s; no production edits during the build.
- Debug: 230 tests, 3 release-only skips, no failures/errors. Release: 230 tests, no skips/failures/errors.
- Release lint: 0 errors, 193 warnings. Existing warning categories are not claimed fixed.
- All four native harnesses passed with ASan/UBSan. Real-stack baseline/current comparison passed. Xray/DNS/core transport suites passed; affected Go wrapper, DNS, FakeDNS, dialer, gRPC and XHTTP cases also passed fresh `-race -count=1` runs using the pinned Go toolchain.
- APK: `pw.idrug.connections`, version 2.0.74 (93), arm64-v8a. Actual manifest has non-exported VPN service and `SUPPORTS_ALWAYS_ON=false`. Removed feature classes are absent from the final R8 mapping.
- The packaged HEV library matches the rebuilt native output: SHA-256 `55da36bf0b81d9aab8820dad861cdc9593eb5b48d71e3a4eeab18e301654ac43`.
- Signed with the existing release key; v2/v3 signatures and 16 KB ZIP alignment verified. Certificate SHA-256 matches 2.0.73: `a48e879e4249dbe2f572dd88ed9527f022241c0f38358071fdee016855cd8d3e`.
- Copied to `C:\Users\bykk\Downloads\iDrugConnections-2.0.74-release.apk` without overwriting earlier APKs. Byte comparison with the signed build output passed.
- APK SHA-256: `1fd16904ad5d88a17017af897876935be029c1c61e18e67c1f9b41d2eecf76bf`.

Android performance/coroutine guidance kept this revision focused on measurable scheduling work and lifecycle cleanup. Material 3 guidance informed the token-based, full-row interval menu with selected semantics; unit/release guidance required regression checks and same-key verification.
