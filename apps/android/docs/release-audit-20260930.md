# Android release audit — 30 September 2026

## Scope and release decision

Physical target: Redmi Note 5 (whyred), Android 13, arm64; Pixel excluded at
the user's request. Candidate baseline: signed 118 / 2.0.85-alpha.21.
This is not certification for every device, network or configuration.
Do not describe unexecuted cases as passed or claim the reported Telegram
incident closed solely from a Redmi Wi-Fi smoke test.

## Changes made in the final audit pass

1. Xray stop completion: registration and draining now have a single ownership
   decision under one lock. Added deterministic and concurrent regression tests.
2. Diagnostic classifier: a successful DNS status containing `failed=false`
   no longer emits DNS_FAILURE. Failure status and error messages remain covered.
3. Diagnostic process lifetime: subtract Android's process start elapsed time
   instead of reporting device uptime under `process_uptime_ms`.
4. Legacy JSON repositories: one FIFO disk writer replaces parallel AtomicFile
   writers. Configuration, subscription and chain mutations are serialized.
   Snapshot reads use AtomicFile.openRead to restore interrupted-write backups.
   Added a slow-old-snapshot/new-snapshot ordering regression.
5. Actual service Xray FD protection uses SelectedNetworkBinding's atomic
   selection/generation check. No physical selection or a stale generation is
   rejected. Optional OEM bind failure still permits an otherwise protected
   socket; tests cover both optional failure and invalidation during binding.

These storage changes concern embedded engine JSON repositories, not a claim
that they caused the user's visible main-screen refresh delay. The main screen
uses ConnectionProfileStore with separate preference-backed records.

## Executed checks

| Area | Evidence / result |
|---|---|
| Release unit suite, final source | 344 tests; 0 failures, errors or skips; explicitly rerun for field-test handoff |
| Stop ownership | Concurrent and deterministic regressions passed |
| Socket binding generation | Strict and optional-bind policy regressions passed; final signed APK TCP Reality and external Smart HTTPS smoke passed |
| XHTTP + TCP Reality | Real HTTPS probes on Redmi baseline 118 passed |
| Germany AWG | Temporary peer scoped to authorized account; real HTTPS IPv4/dual-stack probes passed before revocation |
| Shadowsocks | Isolated host Xray 26.9.9, TCP AES-128-GCM, ADB reverse; active QA SS profile verified, real HTTPS probes passed; host egress matched |
| Server-side Xray account failure | Prior scoped panel-user test switched to independent working reserve; panel user restored |
| SS failure with unusable AWG reserve | Own local SS process stopped. At 19:14:48 UI still showed QA SS; at 19:14:56 it showed reserve Smart. HTTPS through VPN subsequently passed. No manual reconnect |
| Wi-Fi loss/return + Telegram X | Earlier Redmi baseline smoke removed waiting indicator without force-stopping either app; fresh MTProto payload not proven |
| Start/stop resource cleanup | Six earlier physical cycles; same PID, contexts returned toward baseline; no native hang observed |
| Hour-long resources | 115 samples, 17:45:54–18:45:24 MSK, one main PID. PSS 132781→104459 KiB, range 102676–135814; contexts 10→7; threads 84–88. CPU median 1.55% of one core |
| Crash review | No app crash-buffer matches. Probe process exit records were system trimming of empty processes, not core crashes |
| Rendering | Mixed-session gfxinfo: 9939 frames, 299 deadline misses (3.01%), p95 27 ms, p99 93 ms. Not a controlled before/after benchmark |
| Backend SQLite | Read-only quick_check=ok; WAL; zero foreign-key violations; temporary AWG delivery row absent |
| Account isolation / cache policy | Source review plus existing unit tests. No new real login/payment transaction performed |
| Native/packaging | Earlier pinned native tests, sanitizer checks and six ELF alignment checks passed; see previous audit reports |

Hour-long samples were taken while charging; they cannot establish battery drain
or LTE/Doze behavior. No SIM is available on Redmi. The SS failover timing above
is bounded by UI samples, not a precise service-detection latency.

## Remaining risks / unsupported cases

- The user-reported Telegram recovery incident is not signed off across devices.
  Physical LTE handover and fresh Telegram payload delivery remain untested.
- Physical network validation is a ranking preference, not an unconditional
  readiness gate. Do not introduce a mandatory VALIDATED gate without a policy
  for networks blocking Android connectivity checks.
- HEV native stop uses an unbounded pthread_join. A stuck-worker injection and
  bounded ownership-safe recovery design remain necessary; normal cycles did
  not reproduce a hang.
- Late Xray finalization after service executor shutdown requires fault injection
  to verify complete protector/probe/continuity cleanup.
- IPv6-only HTTPS probes failed; baseline physical IPv6-only resolution also
  failed. Full IPv6/DNS leak certification is not established by these results.
- Internal native packet/socket counters still do not describe the active
  datapath reliably. Do not infer MTProto flow behavior from zero counters.
- System kill switch / always-on lockdown is unsupported by this build's
  manifest and lifecycle. If promised for this release, that is a release blocker.
- VMess and OpenVPN are not supported by the current Play protocol model;
  mark N/A, not PASS. Trojan phone-positive TLS and negative TLS matrix remains
  unexecuted; parser/configuration tests are not equivalent to a live tunnel.
- Artifact is arm64-only. armeabi-v7a/x86_64 and physical 16-KiB-page execution
  are not certified. Do not market this artifact as supporting every phone.
- Actual Play purchase/country-account behavior requires the Play track; no
  successful charge or country switch is claimed by this audit.

## Cleanup

Temporary backend delivery removed; exact test AWG peer registry status verified
revoked. No shared inbounds, users, production node services or subscription
dates modified. Original Smart site routing restored. Test AWG removed from
reserves, original one working reserve retained. Local SS server stopped.
Manual QA AWG and SS profiles removed. QA probe helper uninstalled; port 39001
reverse mapping is absent. Original rotation and plugged-in screen settings
restored. Main application data preserved; final signed APK smoke recorded below.

## Final field-test handoff

- Signed APK: Downloads `iDRUG-118-release-audit.apk`, version 118 /
  2.0.85-alpha.21. Current assembleRelease succeeded; all 640 non-META-INF
  entries match the signed artifact. Signature v2/v3 and 16-KiB ZIP alignment
  verified. SHA-256:
  `6bc637256aeca985ab4dc96e291ae4632e366edf1b268bfb679af01c0a23a205`.
- Added localized DNS error presentation: physical network absent -> offline
  message; otherwise server-unreachable message. Four regression tests pass.
  Raw `Unable to resolve host` is no longer displayed through this UI mapper.
- Four HEV native regression scripts rerun successfully: TCP forwarding,
  real lwIP timers, read failures/cancellation and timer shutdown.
- Pinned Xray 26.9.9 targeted behavioral tests rerun successfully: generated
  DNS/routing fixtures, FakeDNS/real-IP routing and sniffing, network resolver,
  rejected/accepted TCP/UDP protection and socket keepalive policy.
- Final TCP Reality and external Smart each passed IPv4/dual-stack HTTPS and
  Google/Cloudflare 204 checks. Earlier Smart TLS failure was not reproduced
  on the latest probe; its cause is not established.
- An already-started Wi-Fi interruption test completed after the user interrupted
  the turn. Wi-Fi was restored in finally; main PID remained 30318 and fresh
  HTTPS checks passed. This is not proof of fresh Telegram payload recovery.
- IPv6 certification deferred explicitly by user; not a blocker for this handoff.
- No further native shutdown workaround introduced. Unbounded join and late
  finalization risks listed above remain open, not falsely marked fixed.
- Next owner: user field test on Pixel/LTE with Telegram. Enable diagnostics,
  reproduce network loss/return and background/unlock, verify a fresh Telegram
  operation without restarting Telegram or iDrug, then collect diagnostics.

## Related evidence

- `redmi-note5-network-qa-20260930.md`
- `telegram-network-recovery-20260930.md`
- `android-audit-continuation-20260930.md`
- Downloads `idrug-118-hour-audit-resources.jsonl`
