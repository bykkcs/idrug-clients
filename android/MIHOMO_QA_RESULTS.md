# Dual-core QA — 2026-10-08

This is an experimental website-channel worktree, not a production rollout.
Branch `feat/mihomo-core-choice`, based on release 124 / commit 846cae4.
Build 125 / `2.0.87-mihomo-test`; Xray 26.9.9 remains the default and selectable.
Mihomo 1.19.32 is an additional core, not a replacement.

## Verified automatically

- Exact release variant: 397 unit tests, zero failures/errors/skips.
- Android lint: zero errors, 223 warnings. Warnings are not a clean-lint claim.
- Native `go test -race`: passed, including 20 repeat start/stop cycles, idempotent
  stop, listener cleanup, rejection of unowned/unprotected outbound sockets,
  preservation of a healthy listener on invalid replacement config, and an actual
  authenticated HTTP CONNECT health request that cannot fall back to DIRECT.
- Kotlin-generated configuration fixtures accepted by the pinned native parser:
  VLESS TLS/Reality, WS, HTTP Upgrade, gRPC, all XHTTP modes and GET/query, Trojan,
  Shadowsocks, SOCKS5, AWG2 and AWG3. This is a config-contract check, not itself a
  traffic-success assertion.
- Real bidirectional TCP and UDP/XUDP payloads against local Xray 26.9.9 servers:
  19 VLESS transport/fingerprint variants; Trojan TLS, Shadowsocks AES-128-GCM,
  authenticated SOCKS5; two generated VLESS Encryption authentication variants.
- Real bidirectional TCP/UDP against isolated userspace WireGuard/AWG servers:
  standard WireGuard, AWG2 with custom junk/headers, AWG3.1 with header protection,
  random trailers and disabled cookies. These do not create host system VPN routes.
- All seven packaged native ELF libraries: 16-KB LOAD/RELRO alignment and W^X passed.
- APK signature matches the existing production certificate (SHA256
  `a48e879e4249dbe2f572dd88ed9527f022241c0f38358071fdee016855cd8d3e`).

## Verified on Redmi Note 5

Android 13 / API33, arm64, custom userdebug ROM, Wi-Fi, no SIM. In-place installation;
account/subscriptions preserved. Test account is idrugllc, no server accounts were
disabled or edited during this experiment.

- Native JNI startup and authenticated main/health listeners succeeded on the
  release-signed APK. No new JNI/native crash appeared in the inspected fresh logs.
- Fresh Mihomo configuration probes returned positive results for several actual
  XHTTP and TCP subscription entries (not merely old cached ping values).
- Active Mihomo core: authenticated SOCKS HTTPS 204 succeeded (0.391 seconds in one
  sample; this includes Windows/ADB/TLS and is not a device benchmark).
- Actual Finland, Germany and Prague XHTTP profiles transferred HTTPS data; observed
  exit addresses changed with the selected location. Chrome on the phone showed the
  same Prague exit as the authenticated core probe, verifying the TUN/HEV path too.
- Hot profile switches Finland → Germany → Prague succeeded without app restart.
- An observed active-run memory snapshot: total PSS ~109 MiB, RSS ~171 MiB; this
  single snapshot cannot establish absence of leaks or superiority over Xray.

The newest APK, including the Trojan SNI fix, was subsequently installed in-place
and its on-device checksum verified:
`5a93192c7429ef490e70527dfb772665e0e3cfb0b8b005ff54c5d2f32bd1370a`.

## Resumed device verification on the exact newest APK

- Fresh complete subscription sweeps: **18 successes / 4 failures with each core**,
  identical configuration IDs and no disagreement. The failures are the two CDN
  routes repeated in both subscription groups. This is an observed baseline parity,
  not a claim that those servers are healthy or that every external VLESS works.
- Xray and Mihomo both transferred HTTPS through the actual Prague profile; Mihomo
  also transferred through actual Finland and Germany profiles.
  Xray ↔ Mihomo selection/start/stop worked without losing account or subscriptions.
- Scoped firewall fault injected only for the iDrug UID on this test phone, with
  an independent automatic cleanup watchdog; no production user/server disabled.
  Prague → Germany → Finland automatic failover transferred actual HTTPS after
  each switch. Measured exit addresses agreed with the selected country.
- Blocking the active route and both selected reserves for ~112 seconds retained
  the current profile without a switching loop. Removing the scoped firewall fault
  restored Finland payload transfer without manually restarting/reconnecting iDrug.
- Temporary userspace AWG2/AWG3 servers on the local lab machine, new private/peer/
  preshared keys only, no host system VPN routes: actual HTTP payload passed from
  the release APK through each Mihomo AWG outbound. AWG3 also passed through Chrome
  on the phone, verifying the full Android TUN/HEV path. Browser DOM contained the
  expected `IDRUG AWG3 DEVICE QA OK` marker, not just a VPN-connected icon.
- AWG3 Smart mode with an explicit IPv4 user rule: actual payload passed; changing
  that rule to BLOCK denied the request; restoring PROXY resumed transfer through
  live runtime reconfiguration, without manual VPN restart. The temporary rule and
  both lab profiles were deleted afterward; account/external subscriptions preserved.
- Screen-off and subsequent unlock: the selected Finland Mihomo tunnel still
  transferred HTTPS. A 40.48-second debug-OFF idle sample used ~0.64% of one CPU core,
  with 83 threads before/after and PSS ~136 MiB. This is a short mixed-runtime sample,
  not a cold-core memory comparison, leak-proof soak, LTE or battery benchmark.

Evidence is in the private local audit's `resumed/` directory: before/after structured
journals, both subscription sweep preference snapshots, exact APK checksum, AWG
probe outputs, lab server log, Chrome lab body and CPU samples. Intermediate probes
during a runtime transition and UI taps obscured by the IME are not counted as
successful user actions; final rule state and actual payload were checked separately.

## Fixes found by this test pack

1. Two upstream data races: log level and skip-auth prefixes. Small pinned-source
   synchronization patches applied; race-enabled suite now passes.
2. Mihomo's Firefox alias meant Firefox 120 and disabled hybrid keyshares by default.
   Xray 26.9.9 Reality rejects such ClientHello. Firefox148/Safari26.3 specs backported
   with proper keyshare behavior; modern Reality scenarios now pass without disabling
   authentication/certificate validation.
3. XHTTP camel-case/acronym option conversion (HTTP/GRPC/sessionID/XMUX) and missing
   default HTTP reuse. Correct mappings and explicit reuse restored.
4. WebSocket custom headers/early-data header were lost. Preserved explicitly.
5. Trojan expects `sni`, not VLESS `servername`, especially for resolved IP endpoints.
   Fixed and covered by a regression plus actual TLS payload transfer.
6. Core readiness previously checked only whether something accepted TCP locally.
   It now authenticates both owned SOCKS listeners with the generated credentials.
7. The selected core is captured once for startup; Smart descriptors and forced
   health checks also follow the shared Mihomo AWG routing path.

## Remaining device gates — not marked passed

1. The saved earlier Wi-Fi interruption journal shows physical network availability
   before core/TUN recreation. Traffic *after that particular interruption* was not
   captured; this is lifecycle-order evidence, not full payload/LTE-handover proof.
   Do not repeat wireless-only physical outage tests without a stable control path.
2. Controlled longer idle/throughput and real battery A/B, debug OFF, on battery power.
   The resumed Redmi run is on AC charge; no claimed energy advantage at this stage.
3. Telegram's reported LTE/handover stall cannot be reproduced on this no-SIM Redmi.
   Screen-off HTTPS and scoped server-failure recovery are not that same scenario.
4. Session ended at the user's request: the optional Xray idle A/B and an additional
   manual-STOP-during-failover device scenario were not completed. They are not passed
   on the basis of host/unit coverage. Temporary AWG profiles, rule and clipboard APK
   were removed; the lab server/watchdog completed, scoped firewall chain is absent.
   Phone left with Mihomo selected, diagnostics OFF, VPN stopped and auto-failover ON;
   tested Germany/Finland reserves retained rather than the original Smart reserve.

LTE/handover cannot be reproduced on this Redmi without a SIM. IPv6 leak, DNS leak,
WebRTC leak, all OEM power restrictions and all possible external configurations
have not been certified by the narrower tests above. Unsupported chains, explicit
TLS version constraints, separate gRPC authority and split XHTTP downlink fail with
an explicit Xray-only message; they do not silently become another transport.

## Artifacts and reproduction

Newest signed APK: Windows Downloads `iDRUG-2.0.87-v125-mihomo.apk`.
SHA256 `5a93192c7429ef490e70527dfb772665e0e3cfb0b8b005ff54c5d2f32bd1370a`.
Detailed logs, release mapping, device captures and compiler fixtures are local in
`/home/bykk/projects/idrug-mihomo-test-20261008`; private device preferences are not
committed. See `MIHOMO_EXPERIMENT.md` for the reproducible suite commands.

No public OTA, website download or Google Play artifact was replaced.
