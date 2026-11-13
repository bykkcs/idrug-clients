# Play 2.0.80-alpha.2 (99)

Built from iDrugConnections-googleplay, not the sideload project.

- Temporary country/Integrity eligibility pause for purchases and Telegram binding.
- Account > Referrals sheet: invite link, share/copy, count, balance, earned rewards,
  up to 50 latest invited users and subscription states, refresh/error/empty states.
- HTTPS referral-link capture, first pending invitation preservation, and retry when
  refreshing the authenticated account. A network/server failure retains the code.
- Existing iDrug upload key; no OTA/self-install functionality.

## Deployment dependency

The matching local server adapter is
`/home/bykk/projects/idrug-play-server-20260913-1554f9/app/api/play_routes.py`.
Deploy its tested eligibility override BEFORE updating the app. Old server validation
requires a country and Integrity token that this client deliberately no longer sends.
Authenticated `GET /api/v1/referrals` and `POST /api/v1/referrals/claim` already exist
in the server snapshot. Telegram accepts both `/start ref_CODE` and `/start CODE`
in the locally updated bot file.

No live server deployment was performed: SSH with the available keys was rejected.
Public `https://idrug.pw/.well-known/assetlinks.json` returned HTTP 404 during release
checks. Publish the Android association with the actual Play signing certificates
before claiming automatic verified App Link routing works.

This build does NOT implement Google Play Install Referrer or guarantee referral
restoration after reinstall, browser-data deletion, or switching devices. Pending
codes are local until the backend confirms them. No device was connected for UI testing.

Do not substitute the earlier Downloads/iDrugConnections-Referral-Release.aab:
it was built from the other project and is not this Play candidate.
