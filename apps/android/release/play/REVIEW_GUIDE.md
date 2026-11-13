# App access instructions — complete before submitting to Google Play

App: iDrug Connections, `pw.idrug.connections`, 2.0.76 (95).
Core purpose: user-initiated VPN client using Android VpnService.

## Reviewer access (BLOCKER)

The app currently uses native Google/Firebase sign-in. The owner must provide a practical,
reusable access flow accepted by Play, with a working account/subscription for reviewers
worldwide. Do not assume a reviewer will purchase service, use a Russian SIM/OTP, provide
personal Google credentials, or contact support. Test the supplied instructions with
someone who has never used the app. Insert credentials only in the private Play Console
App access section, not this file or the repository. A compatible imported demo profile
can demonstrate the tunnel without login but does not unlock all account/payment screens.

## VPN walkthrough / declaration video storyboard (<=90 seconds)

1. Open Connections; use QR/clipboard import with a dedicated active demo profile.
2. Tap connect. Read the in-app VPN data disclosure. Tap Agree and continue.
3. Accept Android system VPN permission. Show connected status and ongoing notification.
4. Show app/site routing settings and explain excluded traffic uses ordinary connectivity.
5. Disconnect using the main button or Quick Settings tile. Show disconnected state.
6. Show Settings → Privacy/account and Request account deletion instructions.

## Foreground service declaration

`specialUse`: VPN runs after an explicit user action and remains visible with an ongoing
notification. It must continue when the app UI is backgrounded to carry user traffic.
Stopping is available from app, tile and notification. No unattended boot VPN supported.

`dataSync`: manually started batch latency checks with progress notification and cancel.
Record the actual start/cancel UI; verify current Play category selection is appropriate
for this use case. Do not claim a different FGS purpose solely to pass a form.

## Payment explanation for review

The binary contains no self-updater, APK downloader or external code installation.
Subscription refresh downloads connection configuration only.

Initial production distribution is Russia only. Play account country is queried from
Google Play Billing configuration, never language or VPN exit IP. Eligible RU purchases
also require server authorization; every purchase rechecks. Unknown/non-RU users can
use existing access/imported profiles but have no checkout UI. Payment-bot binding
is removed from the entire Play build, including RU.
No country override/reviewer concealment logic is shipped. The owner must verify the
current Russia exception before enabling purchases. The backend is deployed on Prague,
but checkout is currently disabled for all Play accounts, including RU. Link the Cloud
project, configure Play Integrity and test real Play-track installations before review.
Integrity is requested only for a purchase, not to gate VPN or existing access. It binds
the recognized app's fresh BillingConfig statement; it is not a residence attestation.
The same public regional policy must apply to reviewers and users.

## Expected tests

- Decline disclosure/system VPN permission: no connection starts; imported profile remains.
- Tap tile before consent: open app; do not start VPN in background.
- Fresh install with no profile/account, expired account and non-RU test account.
- RU authorization allowed/denied, region unavailable, server/network failure.
- No billing failure disrupts an already active VPN or an existing paid subscription.
- Google login/logout, device unlink, server-side account deletion and session invalidation.
- Wi-Fi/mobile transitions, IPv4/IPv6 DNS, routing and reconnect; real 16-KB runtime.
