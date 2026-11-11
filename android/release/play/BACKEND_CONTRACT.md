# Play backend contract — implemented for candidate 95; activation gated

## Temporary override — 2026-09-18

At the owner's request, region/BillingConfig/Play Integrity eligibility and the
legacy payments-enabled switch are paused for both purchases and Telegram binding.
`PlayPaymentPolicy.ENFORCE_ELIGIBILITY` (Android) and
`play_routes.ENFORCE_PLAY_ELIGIBILITY` (server) are currently false.
The client omits `playCountry` and `integrityToken`; the server accepts their absence.
Authentication, account existence, request validation, rate limiting, server prices,
grant expiry and account/session-bound idempotency remain enforced.
Deploy the server adapter before installing the updated client. Existing clients
still contain local country/Integrity checks and require an app update.
To restore the restrictions, enable both flags and restore the operational switch.
The historical strict-mode contract below applies only when these flags are enabled.

These are new, required endpoints. There is no fallback to the old `/api/pay`.
The Android client is not proof of residency or entitlement. A client claim of `RU`
must never by itself authorize payment. Do not geo-detect using the VPN exit IP.
The Prague implementation is in `/home/bykk/projects/idrug-play-server-20260913-1554f9`.
`PLAY_EXTERNAL_PAYMENTS_ENABLED=0` is the default until Play Console setup and real tests.

## GET /api/v1/app/android/play/config

Returns `policyVersion:1`, `paymentsEnabled:false|true`, and public
`cloudProjectNumber:"1075697493779"`. No auth or country is returned. Cache-Control:no-store.
Account-screen visibility checks this switch and freshly queries BillingConfig; it is
not an authorization and does not warm/request Play Integrity. Integrity runs only at purchase.

## POST /api/v1/app/android/play/payment-policy

HTTPS, bearer session, `X-iDrug-Channel: googleplay`, JSON:

```json
{"playCountry":"RU","requestId":"random UUID","packageName":"pw.idrug.connections","versionCode":95,"channel":"googleplay","integrityToken":"standard-integrity-token"}
```

The client queries `BillingClient.getBillingConfigAsync` for every eligibility check
and every purchase attempt. It never stores/caches/logs the country, nor uses it for
analytics, targeting or profiling. Do not retain the submitted Play country server-side
or put it into access/error logs; use only for this payment-policy decision.

Server responsibilities:

1. Authenticate session, verify user exists/not deleted, validate channel/package/version.
2. Require fresh BillingConfig `RU` from the recognized Play application and independently
   decode its standard Play Integrity token with Google. Validate request hash/time,
   package, version >=95, fixed app-signing certificate, PLAY_RECOGNIZED, LICENSED and
   MEETS_DEVICE_INTEGRITY. Integrity certifies app/device signals and request binding,
   **not residence or a Google-signed country**. This is a layered anti-tampering boundary,
   not a claim to determine physical location. Review the service's regional policy before activation.
3. Return denial for absent/conflicting evidence, unavailable dependencies or disabled
   exception. Support a server-side emergency **deny** switch; never a non-RU allow switch.
4. For a permitted request, create a cryptographically random one-use grant, bound to
   authenticated account/session, package/channel/version and request ID. TTL 90 s.
   Store only the minimum grant state required for anti-replay, not a country profile.
5. Do not create an order, charge a user or reserve a purchase during this check.

Allow response:

```json
{"policyVersion":1,"channel":"googleplay","country":"RU","requestId":"same UUID","allowed":true,"expiresInSeconds":90,"authorization":"opaque_urlsafe_random_grant_43_chars"}
```

Deny response: HTTP 200 with `allowed:false` and no authorization, or 403. Unknown fields
are ignored; missing/wrong policy, country, channel, request ID, TTL or grant are rejected.
The client does not display raw server error bodies or attempt an alternate payment path.

## POST /api/v1/app/android/play/payments

Same session and channel headers. JSON:

```json
{"authorization":"grant","requestId":"same UUID","duration":30,"productId":"idrug4_bundle","channel":"googleplay"}
```

Atomically verify and consume grant, re-check eligibility and server-side price/product.
Reject replay, expiry, different session/account, unsupported duration/product and deleted
accounts. Never trust a client price. Enforce idempotency with the request ID so retries
cannot produce duplicate orders. Return HTTPS checkout URL and internal order ID:

```json
{"payment_url":"https://approved-payment-provider.example/checkout/session","uuid":"order-id"}
```

Payment completion must be verified from the provider's authenticated server webhook.
An Android return/deep link only refreshes account status; it must never grant access.
Keep old sideload endpoints independent. Block sideload checkout URLs from Play responses
and non-RU/unknown UI paths. Account API for consumption-only users must not supply
purchase banners, web/Telegram checkout instructions, upsells in names or promotional URLs.

## Other required server/site work

- Publish an Android-specific privacy policy at `https://idrug.pw/privacy`; current live
  text describes mainly the website. It must accurately include Android authentication,
  device IDs, Firebase push, imported providers, VPN processing, retention and deletion.
- Owner confirmed **iDrug LLC / idrugllc@gmail.com**. The app now opens the public
  `/account-deletion` email request page instead of directing users to Telegram.
  The page is not an automated deletion backend or proof of completed fulfillment.
- Deploy a standalone public deletion page, accessible without the app/installation,
  with an actual request route, ownership verification and documented retention periods.
  Account deletion must revoke Firebase/backend sessions, device records/push tokens,
  related personal data and subscriptions as applicable; state lawful exceptions.
- Optional FCM: send only transactional, non-promotional **data-only** messages to Play
  installs, with no purchase CTA. Firebase notification payloads can auto-display while
  app is backgrounded and bypass application filtering. Identify channel at registration.
  Token deletion/rotation must stop delivery; remove old/deleted-account tokens server-side.
  Play registrations now never join shared topics; app rotates old sideload tokens.
  No Play push sender is enabled yet. Verify end-to-end on a real signed upgrade.
- Provide reusable non-expiring review credentials with active subscription and access
  worldwide, without SMS/OTP, payment or geo-restricted login. Do not special-case reviewer
  devices to conceal production functionality. Current Google-native login requires a
  verified practical reviewer access flow before submission.

## Required integration tests before publishing

RU allow/deny; KZ/BY/AM/US; missing Play Store; disconnected Billing service; country change;
offline/timeout; server 404/500; wrong-policy response; expired/replayed grant; concurrent
clicks; logout/login during checkout; duplicate payment webhook; revoked/deleted account;
fresh checkout after returning from a browser; no external upsell for consumption-only.
Run country tests in Play tracks with real tester accounts (internal tests ignore the
production country distribution restriction). Do not add a production country override.
