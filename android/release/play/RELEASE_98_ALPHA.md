# 2.0.79-alpha.1 (98)

Google Play alpha testing candidate, package `pw.idrug.connections`.

## Change

Restores the subscription-details motion from 2.0.74: expand/shrink from the top
using the Material default spatial spec, fade using the fast effects spec, and
animated chevron rotation from 0 to 180 degrees. The existing trailing icon-only
toggle remains. Details expand below the traffic/progress summary, as in 74.

## UI ownership

- HomeViewModel/HomeUiState retains per-subscription expansion state;
  ConnectionScreen renders it and forwards the toggle callback.
- The existing server LazyColumn owns scrolling.
- The parent flexible app bar and nested scroll remain in place.
- This toggle opens no dialog, sheet or navigation destination; the existing FAB
  menu and root snackbar are not changed.
- The callback only changes UI expansion state and performs no network action.

## Handoff

Signed AAB is intended for a testing track in the existing Play Console app.
The alpha version name does not itself publish a release or grant access to open testing.
No Play Console upload or rollout is performed by this build.

This is a focused animation change over 97. It does not claim to resolve the reported
Telegram connection delay. No physical device was available through ADB during preparation.

Verification completed: signed Googleplay APK/AAB build, 238 unit tests (0 failures,
0 errors), full lint, APK signature and 16-KB alignment checks, native artifact checks
for both files, and verification of every AAB payload entry against the existing iDrug
signing certificate. Detailed reports are included in the Downloads handoff.
