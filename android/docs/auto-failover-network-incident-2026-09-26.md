# Automatic failover after a physical-network interruption — 2026-09-26

## Confirmed from source

Before this change, `AutoFailoverCoordinator` skipped a check when the physical
network was missing or changed but did not clear `AutoFailoverPolicy`'s first
failure. A subsequent failed HTTPS check could therefore satisfy the two-failure
threshold and switch profiles. This was a code-path finding, not a physical-device
reproduction.

The original active-tunnel check still runs only when automatic failover is
enabled, a VPN is active, and explicit reserves exist. It is a bounded HTTPS
check through the active tunnel, not an ICMP ping. The separate configuration
tester is now launched only after two failures on one stable physical network.

## New decision path

1. Missing/changing physical network, an inconclusive probe, or a local check
   error breaks the failure streak without forgetting attempted reserves or
   cooldown. A changed network gets a settling interval before another check.
2. On a confirmed two-failure incident, attempt one bounded test round for
   configured, eligible reserves in a disposable probe process, bound to the
   same physical network used by the active tunnel. The round is limited to 45
   seconds and cancelled if the request or network changes; a very long reserve
   list may therefore be only partially tested.
3. Only a reserve that returned verified HTTPS traffic is eligible to replace
   the active configuration. Re-read and compare its saved configuration before
   switching; a deleted, blocked or changed reserve is skipped.
4. If none is verified, keep the current profile and back off for two minutes.
   This is **unknown cause**, not proof that the phone is offline: the probe
   target or every configured reserve could also be unavailable. The system
   rechecks the active tunnel later. A successful automatic switch is still
   verified through the newly active tunnel before confirmation.

The manual latency tester is unchanged. Its displayed milliseconds are an
HTTP-derived estimate, not ICMP RTT, and cached results are never used for
automatic switching. An AmneziaWG reserve sharing the active peer key cannot
be independently probed while that peer is active; it may remain unverified.

## Validation and remaining checks

- JVM policy regression tests cover physical loss, generation change,
  inconclusive checks, reserve history, and bounded retry. `testDebugUnitTest`
  passed 312 tests (3 skipped) and `testGoogleplayUnitTest` passed 312 (0
  skipped); neither had failures or errors. `assembleGoogleplay` completed,
  including R8, using the known AGP lint-analysis exclusion
  (`-x :ui:lintVitalAnalyzeGoogleplay`). The output APK is unsigned.
- A phone is required to exercise Wi-Fi loss/return, Wi-Fi-to-cellular handover,
  all-reserves-fail, one-reserve-works, manual STOP during the tester, and an
  AmneziaWG reserve with a distinct peer key. No device result is claimed here.
- The configuration tester currently verifies one HTTPS provider; failure is
  therefore treated as inconclusive. It does not identify physical-network
  failure versus simultaneous server failure or provider blocking.
- The previously signed 2.0.85-alpha.12 / versionCode 109 bundle predates this
  source change. It must not be described as containing this fix.

## Follow-up audit: recovery hold and AWG path

Two more source-level defects were found while tracing the complete service path:

1. After a core failure, `stopVpnBlocking` clears `socketBinding`, while
   `finishStopVpn` can retain the VPN fd in `failoverHolding`. The old
   `failoverNetworkGeneration` rejected every physical path whose binding was
   null, so the coordinator could wait forever instead of testing reserves.
   In the held-recovery state only, it now accepts the current usable physical
   path. A normal selected-network mismatch still rejects a handover probe.
2. AmneziaWG startup used `setUnderlyingNetworks` directly before establishing
   the new VPN, without updating `socketBinding`. The coordinator therefore
   saw no selected path for an active AWG profile. Startup now selects the path
   through the shared binding and sets it on the VPN `Builder`; establishment
   is guarded by the same selection generation to reject a stale path.

`FailoverNetworkPathPolicyTest` covers recovery hold versus an ordinary
handover, including a binding cleared by cleanup. `SelectedNetworkBindingTest`
covers generation invalidation even when the same network is reselected.
The full debug JVM suite and `assembleDebug` passed after these changes.
`assembleGoogleplay -x :ui:lintVitalAnalyzeGoogleplay` also passed after R8
and resource shrinking; its APK is unsigned. The current Gradle task list does
not contain `testGoogleplayUnitTest`, so no new Google Play-specific unit-test
pass is claimed for this follow-up.

Still unverified on hardware: real core crash while the VPN fd is held,
AWG → verified reserve, Wi-Fi loss/return, Wi-Fi ↔ cellular handover, and
manual STOP during the disposable tester. The prior AAB and published build
do **not** contain these follow-up fixes. The test phone did not appear in
`adb devices`; the previous wireless ADB address also failed to connect.
