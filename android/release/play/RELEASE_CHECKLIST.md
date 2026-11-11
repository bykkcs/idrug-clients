# First Google Play release — gates, not a publication guarantee

Candidate: 2.0.77 (96), `pw.idrug.connections`, Russia-only initial production listing.
Updated 2026-09-16. See RELEASE_96.md for current activation dependencies.

## Implemented locally

- [x] Independent project, original sideload client untouched.
- [x] OTA code/tests, installer permission/path and update UI removed.
- [x] Play-country + short-lived server authorization payment boundary, default deny.
- [x] Consumption-only UI outside eligible RU; Telegram binding restored only behind RU authorization.
- [x] Provider external URL actions remain removed; subscription information is displayed as expandable text.
- [x] Versioned VPN disclosure and consent enforcement in Activity/controller/service/tile.
- [x] Encrypted endpoint policy including chains; certificate bypass cannot be enabled in editor.
- [x] Privacy/deletion instructions in Settings; Google sign-in disclosure; push opt-in.
- [x] Unit tests for payment policy and encrypted endpoint policy.
- [x] Existing subscription refresh, low-battery deferral and tunnel battery work retained.

## Must be completed before production

- [x] Implement and deploy [payment contract](BACKEND_CONTRACT.md) to Prague; 116 backend
  tests passed. Signed Play sessions cannot fall back to `/api/pay`.
- [ ] Configure the missing Google service-account credential on Prague, enable Play
  Integrity in project `1075697493779` (`idrugwg`) and verify decoding permissions.
  Link that project to the app in Play Console for configuration/testing. The three
  Play app-signing certificates have been added to the server allowlist. Install from a
  Play test track, test RU and non-RU accounts, then enable the same public policy before
  review. `PLAY_EXTERNAL_PAYMENTS_ENABLED=0` currently disables all Play purchases, including RU.
- [ ] Confirm current Russia external-payment exception still applies to this service.
  Outside RU, do not add checkout links/instructions or enable alternative billing unless
  separately eligible/enrolled under the applicable Google programs.
- [ ] Confirm legal availability of the service in the targeted territory and payment
  processor restrictions; Google acceptance is not legal/regulatory approval.
- [ ] Approve actual data inventory, purposes, recipients, retention and deletion timeframes
  with the service owner. Do not invent a no-logs claim or storage location.
- [ ] Update and publish Android privacy policy on a public, non-geoblocked HTTPS HTML page.
  A policy page must not be a payment-redirect or contain purchase-promoting navigation
  for consumption-only users. Put the same URL in Play Console and the app.
- [x] Publish standalone deletion request page: `https://idrug.pw/account-deletion`,
  owner-provided **iDrug LLC / idrugllc@gmail.com**; link it from Settings.
- [ ] Confirm deletion support fulfillment, test complete end-to-end removal, finalize
  retention across backups/Firebase/VPN nodes and enter deletion URL in Play Console.
- [ ] Audit actual FCM server payloads/token lifecycle and identify Play registrations;
  no background notification promotions or links circumventing country restrictions.
- [ ] Create/verify an **organization** developer account for VPN distribution; supply
  legal organization details, D-U-N-S where required, contacts and verification documents.
- [ ] Reserve/check application ID availability. Enroll Play App Signing using the existing
  app-signing identity if retaining upgrade continuity; keep upload key separate where
  appropriate, outside the project. Verify Firebase OAuth SHA-1/SHA-256 and review login.
- [ ] Complete target-country selection (RU only), content rating, target audience,
  ads declaration, app access, Data safety, VPN and foreground service declarations.
- [ ] Give reviewers working reusable account/access instructions in English, including
  a way to reach every gated feature without paying or relying on a local OTP/SIM.
- [ ] Record <=90-second VPN demo: disclosure, agree, Android permission, connect, tunnel
  notification, split routing and disconnect. Also show user-started latency-check service
  and cancellation for `dataSync` if that FGS declaration is required.
- [ ] Supply real screenshots, 512×512 store icon and 1024×500 feature graphic; no mock
  performance claims, guarantees of anonymity or misleading branding. See STORE_LISTING.md.
- [ ] Resolve any native 16-KB compatibility findings and run on a true 16-KB Android
  device/emulator with compatibility mode disabled; packaging alignment alone is insufficient.
- [ ] Run Play pre-launch report and real tests on Android 7/13/15/16, RU + non-RU accounts,
  fresh install and signed upgrade, Google login, active/expired account, tile state,
  Wi-Fi/mobile transitions, DNS, routing bypass, sleep/wake and battery saver.
- [ ] Check rejection/offline/privacy cancellation at 200% font, TalkBack, landscape and
  predictive back. Verify cancelling either consent never starts VPN or Google sign-in.
- [x] Publish matching modified native sources and link them from packaged notices:
  `https://idrug.pw/downloads/source/native-sources-2.0.75-94.tar.gz`.
  The native source inputs remain unchanged in RC 96.
- [ ] Archive RC 96 AAB/APK, mapping, native symbols, matching sources, checksums,
  signing fingerprint and verification reports in Windows Downloads.
- [ ] Upload to an appropriate test track first. No automatic production publishing script.

## UI ownership / behavior preserved

HomeViewModel owns account/availability and business jobs; HomeActivity owns permission
launchers and transient disclosure visibility. Settings keeps its existing LazyColumn
and nested app-bar scrolling. Dialog text scrolls for long translations/font scaling.
Existing root snackbar remains the only in-app transient-message host. Profile hero,
sign-out placement, FAB QR/clipboard actions, routing and predictive back are unchanged.

## Policy sources

- [Russia billing exception](https://support.google.com/googleplay/android-developer/answer/11950272?hl=en)
- [Payments](https://support.google.com/googleplay/android-developer/answer/9858738?hl=en)
- [Consumption-only FAQ](https://support.google.com/googleplay/android-developer/answer/10281818?hl=en)
- [Country targeting](https://support.google.com/googleplay/android-developer/answer/7550024?hl=en)
- [Billing country API / data restrictions](https://developer.android.com/google/play/billing/integrate)
- [Device and network abuse / executable updates](https://support.google.com/googleplay/android-developer/answer/16559646?hl=en)
- [VPN policy](https://support.google.com/googleplay/android-developer/answer/12564964?hl=en)
- [User data](https://support.google.com/googleplay/android-developer/answer/10144311?hl=en)
- [Account deletion](https://support.google.com/googleplay/android-developer/answer/13327111?hl=en)
- [Organization account](https://support.google.com/googleplay/android-developer/answer/10788890?hl=en)
- [Reviewer access](https://support.google.com/googleplay/android-developer/answer/15748846?hl=en)
- [FGS declarations](https://support.google.com/googleplay/android-developer/answer/13392821?hl=en)
- [16-KB pages](https://developer.android.com/guide/practices/page-sizes)
- [App signing](https://developer.android.com/studio/publish/app-signing)
