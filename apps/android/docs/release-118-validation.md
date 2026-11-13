# Release 118 validation

Version: 2.0.85-alpha.21 / 118. Previous packaged release: 117.

## Scope

- Includes the existing September 29 account-session cache fix, which was absent from the September 27 AAB 117. Cache reuse remains bound to the current bearer-session fingerprint.
- Visual-only changes: neutral `surfaceContainer` navigation/settings icon-button backgrounds, including the configuration editor; spacing instead of hairline separators inside existing rounded tonal groups in settings, account, routing, DNS/system rules, support categories, and referrals.
- Scroll owners, flexible app bars, transient surfaces, callback behavior, predictive back and minimum touch targets are unchanged.
- The border around the small connection-status dot is intentionally retained: it separates the indicator from the power control, not a list row or group.
- No speculative Telegram/Xray timeout or forced wake-reconnect change was added based on inconclusive diagnostics.

## Gates

Record build, signing, automated tests and Redmi device checks below before presenting this as validated. An APK installed directly does not validate Google Play billing. Do not publish automatically.

## Automated verification

- Signed `assembleGoogleplay` and `testGoogleplayUnitTest` (using the release-host-test init script): successful.
- 331 tests in 65 suites; zero failures, errors or skipped tests.
- APK package/version: `pw.idrug.connections`, 118 / 2.0.85-alpha.21.
- APK signer SHA-256: `a48e879e4249dbe2f572dd88ed9527f022241c0f38358071fdee016855cd8d3e` (existing release key).
- APK signature verification, 16-KB ZIP alignment, and six packaged native ELF checks: passed.
- Delivered APK SHA-256: `3c925ffd33055679f8c39f7271285ff367d3ef5168910f47b61798bad80d2bae`.

## Device installation gate

Redmi Note 5 / Android 13 was paired successfully. Existing version 117 rejects an in-place update with `INSTALL_FAILED_UPDATE_INCOMPATIBLE`: installed certificate differs from the release signing key. No user data was removed in this attempt. Reinstallation requires confirmation; retained-data migration is not validated by a clean install.
