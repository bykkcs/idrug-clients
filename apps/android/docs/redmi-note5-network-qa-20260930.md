# Redmi Note 5 network/performance QA — 2026-09-30

## Scope and evidence

Physical whyred / Redmi Note 5, Android 13, sdm660 reported by firmware.
Installed baseline: 118 / 2.0.85-alpha.21, production signature.
Device was on AC power, battery 100%, initial temperature 29 C.
Battery consumption is NOT measured in this session.
System log capture: Downloads/idrug-redmi-qa-20260930.log.

## Baseline observations (not an optimization comparison)

- Process 18552 before the update attempt. VPN initially off; PSS 51,782 KB.
- Selected existing Smart XHTTP profile connected; foreground VPN service present.
  This establishes lifecycle startup, not independently verified remote HTTPS reachability.
- PSS after connection 105,592 KB.
- Eight semantic VPN/Profile navigation cycles: 780 rendered frames,
  20 janky frames (2.56% platform metric), legacy metric 4.87%; p95 27 ms,
  p99 150 ms. These metrics are not interchangeable with startup performance.
- PSS after cycles 109,598 KB; one Activity, six AppContexts.
- Screen off for approximately 45 seconds: PSS samples 96,160 / 95,805 /
  95,825 KB. Foreground VPN service survived wake. Too short to establish
  absence of leaks, natural Doze survival or Telegram recovery correctness.
- No matching FATAL EXCEPTION / Fatal signal / application ANR was found in
  the captured log during the examined portion. This is not full crash coverage.

## Implemented correction

IDrugVpnService.buildTun now calls setMetered(false) on API 29+.
The Xray path inherits physical-network meteredness, matching the existing
AWG path. Android previously treated Xray VPN as metered even over Wi-Fi.
This is a real policy inconsistency, NOT yet proof of the Telegram root cause.

Validation: full debug test task passed, 331 tests, 3 skipped, zero failures/errors.
Release R8/lintVital/assemble succeeded. APK signed with the production certificate
a48e879e4249dbe2f572dd88ed9527f022241c0f38358071fdee016855cd8d3e.
apksigner verification and zipalign -c -P 16 4 passed.
Candidate: Downloads/iDRUG-118-network-metering.apk
SHA256: 543ca606e5e1821c972f18a9be33a4d4c74a9e49a949ce11765c93e2f105caea.
The first installation attempt lost ADB transport. A separate push followed by
pm install -r succeeded without data clearing. Application process restarted as
26932. Reconnected through UI after unlock. Active Xray VPN has NOT_METERED
on the Wi-Fi underlying network, confirming the correction on this device.

## Additional executed checks

- Release host tests: 331 tests, zero failures/errors/skips before the recovery
  policy correction. The release test init script now enables the actual release
  build type, not only its googleplay sibling.
- Eight start/stop cycles: foreground service present on every start and absent
  on every stop. No application data clearing required.
- Browser HTTPS request to api.ipify.org returned 31.77.206.101. This establishes
  application-network HTTPS reachability, not a complete DNS/IPv6 leak test.
- Six device-sheet swipe dismissal cycles completed without a stuck sheet.
  878 frames, 26 janky (2.96%), p95 24 ms, p99 125 ms. Long frames remain.
- Approximately five minutes screen off: foreground VPN survived all samples
  and wake. PSS fell from 131,433 KB to 100,421 KB. CPU dump entries were the
  same historical averaging window: they are NOT five independent CPU samples.
- Native Go race checks passed for AWG, Xray, controller, DNS, FakeDNS, gRPC
  and split HTTP targets. Full gRPC/split HTTP host tests also passed.
- Native HEV TCP boundary/backpressure/EOF, read-failure recovery, timer and
  real lwIP timer regression scripts passed, including their sanitizer checks.
- Signed metering APK: six ELF packaging checks passed, along with signature
  and 16-KB zip alignment checks. A physical 16-KB-page device was not tested.

## Recovery policy corrections under validation

Recovery now requires both the enabled preference and at least one valid reserve.
Disabling it or removing the last reserve stops an unverified successor or a
retained error tunnel, but must preserve an ordinary healthy connected tunnel.
Editing a nonempty reserve list no longer clears the successor verification flag.
STOP rechecks the lifecycle request, current settings and provisional/held state
under the lifecycle lock, so a stale cancellation cannot stop a newer connection.
Two regression tests cover recovery eligibility and cancellation state policy.
Final source release host suite passed: 333 tests, zero failures/errors/skips.
Full release lint passed with 0 errors and 244 warnings. No mechanical conversion
of persistence commits was made: durability/ordering must be considered first.
The first final rebuild lost its Gradle daemon under host memory pressure; kernel
OOM evidence was recorded. An isolated, single-worker 2-GB-heap rebuild succeeded.
Signed candidate: Downloads/iDRUG-118-network-qa.apk
SHA256: f99b7130042ffeddefc8de28fee8b067dc342e50a19faf8495b036d105aa0614.
Production certificate matches the baseline; signature, zip alignment and all six
native ELF checks passed. Candidate installed over existing app without data
clearing after USB access was established; transfer hash matches, PID 5450.
No pass is claimed for real reserve fault injection.

## Additional stability scenarios and current device blocker

- Forced deep Doze for 30 seconds reached IDLE with foreground service and
  unchanged PID 26932. `deviceidle unforce` restored ACTIVE; mForceIdle=false
  was verified. This is a short forced scenario, not natural overnight Doze.
- Telegram X foreground/background return was examined without sending messages.
  No Connecting indicator was reproduced. This is not the Pixel client's failing
  session and does not demonstrate that the reported Telegram bug is resolved.
- Wi-Fi loss test: before disabling, a detached delayed shell was demonstrated
  to survive its caller and create a readiness marker. A second delayed command
  was scheduled to enable Wi-Fi after 8 seconds and again after 20 seconds.
  After `svc wifi disable`, ADB disappeared and did not return. Old IP .215 has
  no neighbour response; mDNS advertises only the other phone. The scheduled
  rollback could not be observed after disconnection. The test is BLOCKED,
  not passed; manual Wi-Fi/ADB restoration was requested. Do not repeat Wi-Fi
  disabling over the sole wireless control channel without an independent route.
- Current full candidate's installation, healthy-connection failover setting
  edits, actual error/reserve switching and post-network-loss reachability remain
  pending. The metering-only APK is still the last confirmed installed build.

UPDATE after USB connection: serial 63846d94 is authorized. Wi-Fi is enabled and
connected at .215; USB removes the sole-channel network-test dependency. Final
candidate installed successfully. On an ordinary healthy XHTTP connection,
enabling with no reserves, disabling, adding a Finland reserve, and removing the
last reserve all preserved the foreground service. UI remained protected.
Failover settings returned to disabled/no reserves, their initial state.
Provisional/held cancellation still needs fault injection; ordinary healthy
connection preservation is now verified on device.

## Coverage gate

| Area | Evidence/status |
| --- | --- |
| Kotlin release policies/config/rules/account lifecycle | PASS host suite, 333/333 |
| Native regression/race/sanitizer tests | PASS scoped targets listed above |
| Release lint/signature/ELF packaging | PASS; lint warnings remain |
| Physical start/stop, UI navigation, sheet dismiss, short sleep | PASS metering candidate |
| Short forced Doze | PASS service survival only |
| Real HTTPS traffic on XHTTP | PASS one browser request |
| Final candidate installation and healthy settings transitions | PASS USB device; provisional/held fault cases pending |
| Telegram failure root cause/recovery | NOT REPRODUCED, unresolved |
| DNS/IPv6/WebRTC leak certification | NOT COMPLETED |
| Kill switch | UNSUPPORTED, implementation/release blocker if required |
| Wi-Fi/LTE handover, battery drain | NOT RUN: no SIM, AC charging |
| Other ABIs/16-KB physical device | NOT RUN; packaging checks are not runtime checks |
| VMess/OpenVPN | N/A: absent from supported outbound enum in this build |
| AmneziaWG/Reality/Trojan/Shadowsocks device integration | Host coverage only; real protocol runs pending |

## Open issues / required coverage

1. System kill switch is NOT implemented: SUPPORTS_ALWAYS_ON=false;
   null-action system starts currently stop the VPN service. Enabling the manifest
   alone would be unsafe without validated account/profile restoration.
2. Telegram after long idle: capture the actual failing interval and correlate
   application connection state, DNS/bootstrap, transport and physical network.
   A healthy separate probe does not prove stale individual flows recovered.
3. Current DNS_FAILURE event is a text-classification bucket, not a typed
   cause. Diagnostics need bounded, secret-free phase/reason information.
4. Core DoH routing shares the chosen proxy; redundant resolvers cannot recover
   a stalled transport. Do not add direct DNS fallback as a disguised fix.
5. Verify reserve failover with real injected server/network faults and manual
   STOP/config/account races; host policy tests alone are insufficient.
6. Long-duration leak/FD/thread/CPU measurement and controlled before/after UI
   comparison remain necessary. No broad optimization claim is justified yet.
7. Wi-Fi/LTE and airplane-mode tests must preserve an alternate ADB route or
   arrange reconnect; this session uses Wi-Fi ADB.
8. Recovery eligibility/cancellation corrections above require final release
   tests and real-device validation before release sign-off.
9. This artifact packages arm64-v8a only. armeabi-v7a/x86_64 are unsupported,
   not passed. Current firmware has no SIM: LTE handover is not executable here.
10. OpenVPN is not a supported engine in this application build. Protocol support
    must be established from the actual implementation, not the initial broad
    test-plan wish list. Unsupported combinations are N/A, never counted as pass.

No account deletion, app data clearing, subscription mutation, battery-stat reset,
production server fault injection or hotspot gateway implementation performed.

## Authorized PasarGuard fault test — 16:24 MSK

The preceding no-server-mutation statement describes the earlier baseline only.
The user subsequently explicitly authorized fault injection for idrugllc ONLY
and imported/configured the independent working reserves personally.

- Exact target resolved from production DB: idrugllc@gmail.com,
  PasarGuard username idrug_idrugllc_LuE4Xq32, panel user id 541.
- Original status active. Before changing it, a dedicated systemd timer on Prague
  scheduled a scoped restore to active in 180 seconds. No other panel user,
  inbound, node, firewall or subscription validity/expiry was changed.
- Disabled at 16:24:43.058 MSK. A later read at 16:27:04 confirmed disabled,
  so the successful browser test did not occur after a hidden restoration.
- Device journal: reserve probe process starts 16:24:55.698, VPN_SWITCH
  16:24:56.591, TUN_ESTABLISHED 16:24:57.334, HEV_READY 16:24:57.336,
  switch complete 16:24:57.393. Switch begins ~13.5 s after disable; TUN ready
  ~14.3 s. These are lifecycle timings, NOT a measured first-successful-byte time.
- Subsequent fresh Chrome HTTPS request to api.ipify.org succeeded with external
  address 2.26.105.128 while user 541 remained disabled. App selected header
  changed to the reserve Smart/YouTube route. Main service PID remained 5450.
- Scoped timer restored user 541 to active; restoration verified by panel GET.
- Diagnostic evidence: Downloads/idrug-diagnostics-1790775113089.zip;
  browser evidence: Downloads/idrug-redmi-failover-browser.png.
- A temporary, separate share-target helper copied only the user-selected iDrug
  diagnostic ZIP to Downloads. No external message was sent. Helper uninstalled
  immediately after the export; main app signature/data remained unchanged.
- Independent working subscription was neither blocked nor modified. No AWG
  peer was created by the preparatory helper: its source was written locally,
  but not executed on Germany. No other customer's peer was used.

Result: PASS for this configured Xray outage -> working reserve -> actual HTTPS
scenario. Still not coverage for AWG <-> Xray, every intermediate failing reserve,
all-reserves-failed waiting or physical-network outage.

New observability defects: exported generic failover marks become `redacted`,
losing reserve counts/reasons. Numerous INFO DNS_FAILURE events have failure=NONE;
they must not be read as proof of a user-visible DNS outage. `runtime.process_uptime_ms`
was 273,985,972 although process 5450 started with this install: review whether it
actually reports device monotonic uptime rather than process lifetime. These
issues are recorded for the larger audit, not silently claimed fixed.
