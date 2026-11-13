# Play 2.0.81-alpha.3 (100)

Source: `/home/bykk/projects/iDrugConnections-googleplay`.
Package: `pw.idrug.connections`. Distribution: Google Play; no OTA installer.
Upload signer: existing iDrug key (SHA-256
`A48E879E4249DBE2F572DD88ED9527F022241C0F38358071FDEE016855CD8D3E`).

## Changes from 99

- Redesigned the Referrals bottom sheet using the existing Material 3 Expressive theme.
- Prominent balance, grouped invitation/earnings statistics, one primary invitation action.
- Copy-link feedback and a compact refresh action; grouped member rows with subscription status.
- Statistics stack on narrow content widths and with larger fonts.
- Separate sharing failure from loading failure; preserve loaded content during refresh errors.
- Added three layout-policy tests and Compose previews for populated, empty, loading and error states.

Referral API, attribution rules, payments and Telegram linking remain as in 99.
No backend or bot deployment is part of this release build.

## Local verification (2026-09-18)

- `bundleGoogleplay`: successful; signed production AAB, code 100, version 2.0.81-alpha.3.
- `testGoogleplayUnitTest`: 243 tests, zero failures/errors.
- `lintVitalGoogleplay`: successful in the release build.
- Signature verifier: all 668 payload entries signed by the expected existing key.
- Bundletool 1.18.3 validation: successful; package/version read from the final bundle.
- Packaged native libraries: all six pass ELF 16-KB LOAD/RELRO checks.
- Artifact scan: no forbidden OTA/self-install markers.

## Remaining manual checks

The previews are source fixtures, not evidence of rendered screenshots. This redesign has not
yet been inspected on a real device. Verify scrolling, font scale, copy/share, loading/error
states and dismissal in internal testing before promoting the release.

This build still does not implement Play Install Referrer or guarantee attribution after
reinstall/browser-data deletion/device changes. Keep the existing policy review and account
access checks when promoting any Play build; a successful local build is not Play approval.
