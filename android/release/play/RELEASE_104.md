# 2.0.85-alpha.7 / 104

## Device limit

Explicit DEVICE_LIMIT_EXCEEDED responses persist a per-subscription block without deleting
configurations. Cards are disabled, neutral-toned and labelled. Controller and VPN service
reject blocked starts; failover and latency tests exclude them. An affected active session
is stopped. A full device count alone does not block already authorized devices.
Only a successful full subscription fetch clears the block (not offline failure or HTTP 304).
See docs/subscription-device-limit.md.

## Support

Native account sheet follows existing referrals/devices Material 3 surfaces. Its flexible
app bar is attached to the actual list; drafts have discard confirmation, close has confirmation,
chat text can be selected, errors remain inline, and input accounts for IME.
Android ViewModel retains screen state across rotation. Reads stop when the sheet or activity
is no longer visible. Open chat polls incremental messages every 5 seconds; list every 15.
HTTPS requests use the existing secure session, bounded responses, no redirects and no
automatic POST retry. Session changes invalidate responses. Uncertain sends retain the draft.
Drafts are in-memory, not durable after process death. No new permissions or analytics.

Prague production API inspected read-only on 2026-09-22:
GET/POST /api/v1/support/tickets; GET /{id}?after_id=; POST /{id}/messages; POST /{id}/close.
Operator replies use the existing backend/bot shared ticket store. Client sends text and app
version; server attaches existing account diagnostics. Attachments are not exposed because the
deployed client API does not support authenticated binary attachment access. No production
tickets were created or modified for tests. Anonymous GET returned HTTP 401.

## Automatic reconnect presentation

The service publishes the intended configuration as soon as automatic switching is accepted.
UI selects that location/transport immediately, but all connected indicators stay off until
traffic verification. Explicit automatic-reconnection / waiting-for-reserve status appears in
the main UI and notification. Stop remains enabled while automatic recovery is active.
Manual selection and navigation remain unchanged. Tests exercise location/transport switch,
verification and stopping separately.

## Verification scope

Final local verification: 288 unit tests passed, zero failures/errors/skips. Full lint completed
with 0 errors and 210 warnings. Bundletool 1.18.3 validation passed and manifest versionCode
is 104. Existing production certificate matched for the AAB and APK; all six native libraries
passed alignment checks and APK 16 KB zip alignment passed. No new production ticket was sent.

Run scripts/verify-play-release.sh for exact googleplay host tests, full lint, signed AAB/APK,
native alignment and pinned certificate verification. ADB found no connected device.
Real-device Xray/AWG handover, server blackout, background/resume, accessibility/font scaling
and end-to-end operator reply validation are still required. This is not proof of seamless
handover or process-death leak protection; Android Always-on remains unsupported.
