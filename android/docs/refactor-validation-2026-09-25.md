# Behavior-preserving refactor validation (2026-09-25)

Baseline: the physical Redmi Note 5 stress run on installed alpha.12/versionCode 109 is recorded in `live-stress-2026-09-25.md`. No confirmed monotonic memory leak or VPN idle CPU regression was found there. This source checkout has no Git metadata, so changes are recorded here; no production release is implied.

## Small improvements

1. `HomeViewModel.refresh()` now reads subscription block metadata off the main thread once per profile, outside the `StateFlow.update` retry lambda. The same block flags are published for each location; repeated JSON decoding per location was removed.
2. Removed `refreshPlayPaymentEligibility()` and its repository/gateway visibility probe. Its result was discarded and the UI state remained `playPaymentAvailable=true`; the authenticated check in `createPayment()` and `telegramBinding()` remains unchanged.
3. `ConnectionProfileStore.isConfigurationBlocked()` scans indexed metadata once per profile instead of calling `profileNames()` and decoding each entry again. A shared `SubscriptionMetadata.blocksConnection` rule keeps both block checks aligned. The new instrumentation scenario covers manual, blocked-account, allowed-subscription and deleted-profile cases.
4. Account summary/device responses now verify that their request's session is still current before applying the response. A late response from a previous session is cancelled rather than treated as a 401 for the new session. Unit tests cover same-session, signed-out and switched-account decisions.
5. `HomeViewModel.refreshAccount()` clears its loading state in `finally` only when that same refresh job still owns it. This covers cancellation after a token rotation without clearing a later job's state.

## Validation

- `:ui:testDebugUnitTest` passed after changes 1–2 and again after change 3.
- `:ui:compileGoogleplayKotlin` passed after changes 1–2 and again after change 3.
- `:ui:compileDebugAndroidTestKotlin` passed for the new storage scenario. The instrumentation test was not executed on the physical phone: running the debug target would replace its locally test-signed Google Play build.
- After change 4, `:ui:testDebugUnitTest` and `:ui:compileGoogleplayKotlin` passed. Both new JVM policy suites ran three tests with zero failures.
- Final `:ui:testDebugUnitTest :ui:assembleGoogleplay` passed after all source changes, including R8 and vital lint. The unsigned output is `ui/build/outputs/apk/googleplay/ui-googleplay-unsigned.apk` (46 MB).
- This project does not expose a `testGoogleplayUnitTest` task; `testDebugUnitTest` is the available JVM test variant.
- The cancelled-refresh loading path was reviewed and compiled, but has no dedicated UI/instrumentation execution yet. No physical-device improvement claim is made from the build alone.

## Physical-device smoke (same day)

- The previously installed APK was saved before replacement. Its signing certificate matched the local Android debug key. The new APK was signed with that same certificate, and `zipalign -c` plus `apksigner verify` passed. The durable local-test artifact is `ui/build/outputs/apk/googleplay/ui-googleplay-local-test-signed.apk` (SHA-256 `331ffea55fdee131e6c3060c5cfc1f188421e93fe1a559cc7532904f2ba7a5c6`). It is **not** Play production-signed or published.
- Installed over the existing alpha.12/versionCode 109 app without uninstalling or clearing data. The signed-in account and active subscription remained visible (23 days; expiry 18 Oct 2026; 1/5 device slots).
- Smart profile connected; Android reported VPN connected, and Chrome opened Google and example.com. Three additional Smart connect/disconnect cycles succeeded, with Android VPN state agreeing with the UI. The observed 4.3–4.8 s cycle timings include UI dumps and ADB checks, so they are not tunnel-only latency measurements.
- No iDrug fatal exception or ANR was observed in the sampled device log. This is a smoke test, not a battery or long-duration stability conclusion; the phone was charging.
- The final state is the new APK installed, Smart profile selected, VPN disconnected, and diagnostic logging disabled. No backend changes were made.

## Existing Prague profile failure (recorded for follow-up)

1. Select `Прага YouTube без рекламы` / `VLESS · XHTTP`, connect and wait until Android reports VPN connected.
2. In Chrome, Google fails with `ERR_QUIC_PROTOCOL_ERROR`; example.com fails with `ERR_CONNECTION_CLOSED`. Force-stopping and reopening Chrome did not clear these errors.
3. Switch to Smart on the same phone/network: Google and example.com load. Reinstall the saved pre-refactor APK over the app and repeat Prague: the same two errors occur. Restore the new APK and Smart works again.

The A/B reproduction shows this Prague failure predates the refactor; it does **not** identify whether the fault is client profile configuration, Prague origin, or an intermediate network path. Diagnostic logging was enabled only for the reproduction and then disabled. The generated ZIP was available only through the app's non-exported file provider; no local share target was available, and it was not sent externally. Investigate the Prague profile independently before claiming it is healthy.
