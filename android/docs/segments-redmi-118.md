# Segmented list preview — version 118

Scope: visual correction only, following the user's connected-segment screenshot. No AAB requested for this pass. Version code remains 118; the preview APK has a distinct filename/hash.

## UI ownership

- HomeActivity/HomeViewModel still own navigation and screen state.
- Settings/About retain their LazyColumn and the root flexible top app bar; routing/account keep their existing scroll owners.
- Dropdown, disclosure, payment and support surfaces retain their existing state and callbacks.
- Settings switches still mutate the same preferences immediately; row click actions and selection semantics are unchanged.

## Rendering

`SettingsSegment` uses `ListItemDefaults.segmentedShapes(index, count).shape` and zero-elevation tonal Surface. Existing row content and interactions are retained. `ListItemDefaults.SegmentedGap` supplies the visible screen-colored gap; there is no filled parent Surface spanning the gaps. First/last/single-item shapes are supplied by Material, without a custom measuring/drawing pass or geometry state.

Applied to settings and About rows, failover preferences, subscription interval/battery preferences, routing choices, DNS/system preferences, linked accounts, payment choices and support categories. Existing selected colors remain in payment/support choices. Informational failover text is outside the two interactive segments.

## Verification

- Signed Google Play APK build completed successfully; 331 unit tests passed, with no failures/errors/skips. No AAB was built.
- APK signature and 16-KB ZIP alignment checks passed; all six packaged native libraries passed artifact checks.
- APK: `C:\Users\bykk\Downloads\iDRUG-118-segments.apk`.
- SHA-256: `a97b75cd39179c158e4af80bb6253cc591a21b77cbd4a25ac32874c12c317162`.
- Redmi Note 5 / Android 13 updated in place successfully using push install after a streamed-install attempt failed. Existing login/data were retained.
- On-device dark-theme screenshot confirmed visible gaps, rounded outer corners and smaller inner corners; screenshot: `C:\Users\bykk\Downloads\idrug-118-segments-settings.png`.
- Reserve-list action opened its modal; current application PID had no crash-buffer entries during the smoke check.

These are focused UI/build checks, not full VPN, billing, battery or rendering benchmarks. No claim of measured performance improvement or VPN/core fix is made for these visual changes.
