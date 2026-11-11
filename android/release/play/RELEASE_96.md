# iDrug Connections Play 2.0.77 (96)

Prepared 2026-09-16. Supersedes RC 95 implementation notes where they differ.

## Requested changes

- Telegram subscription binding is restored for eligible RU Play accounts. The row
  uses the existing linked-accounts group and obtains a fresh country/Integrity grant
  before opening the configured bot's existing migration flow. No static bot fallback.
  Returning from Telegram or checkout reloads the account and synchronizes the subscription.
- The existing RU purchase UI and checkout route are retained. The backend now trusts
  the three Google Play app-signing certificates from the owner's certificates.zip,
  rather than the local AAB upload/signing certificate. A shared emergency-disable
  switch still governs purchases and Telegram binding.
- After successful device unlink or an already-removed response, the app reloads the
  device list and immediately downloads the account subscription once the slot is free.
  Pending panel deletion is reconciled at most six times (10 seconds of delays), only
  in the foreground and with the same account session. Unresolved removal is retried
  on the next foreground entry. The old per-URL auto-sync suppression no longer blocks
  recovery after a device-limit failure. There is no recurring background polling.
- Subscription announcement/description text is visible again in an expandable section.
  Provider URL buttons are not restored; checkout and Telegram use account actions.
- Fresh-install Traffic Rules default to IPv6 only. Sniffing, DNS hijacking, ICMP bypass,
  QUIC blocking, ads blocking, Mux and XUDP default off. Explicit stored choices remain.

## UI ownership

HomeViewModel owns account operations, action availability, deletion reconciliation and
the external-return refresh flag. HomeActivity forwards callbacks and opens browser intents.
AccountScreen keeps its LazyColumn, linked-accounts group and existing flexible app bar;
Connections keeps its existing subscription expansion state and scrolling. No new navigation,
sheet or snackbar host. Destructive device confirmation is unchanged.

## Activation dependency discovered on Prague

On 2026-09-16 the owner's service-account credential for project `idrugwg` /
`1075697493779` was installed privately on Prague, outside this release bundle.
The dedicated Play credential path does not enable Firebase push notifications.
The API was enabled by the owner and the service-account probe no longer returns
`SERVICE_DISABLED`. The public server flag is now active. The probe uses an invalid
token, so HTTP 403 is expected and does not replace a real Play-track checkout test.
Purchases and Telegram binding are now exposed for eligible RU Play accounts.
No valid Integrity token, real charge or actual subscription merge has been tested in this run.

The account and VPN disclosure behavior remains as in RC 95 pending clarification of
the ambiguous request to remove policy screens. VPN consent is already stored once per
disclosure version. Android's system VPN permission is separate.

## Verification

- Backend: 116 tests passed, including authenticated RU grants, cross-session and
  replay denial, Telegram/payment grant separation, fixed bot destinations, all three
  Play signing certificates and rejection of the old local upload certificate.
- Android: 238 unit tests passed, including immediate/pending/timed-out removal recovery,
  logout/cancellation and the IPv6-only fresh-install defaults.
- Exact signed release build succeeded. Full lint: 0 errors, 203 warnings.
- APK signature and 16-KB zip alignment passed; native artifact checks passed for
  APK and AAB; all 668 AAB payload entries verified against the existing signing key.
- No ADB device was connected when checked during this build.

## Sources checked

- [Current Russia billing exception](https://support.google.com/googleplay/android-developer/answer/11950272?hl=en)
- [Play Integrity setup](https://developer.android.com/google/play/integrity/setup)

The Russia exception does not extend to other countries just because the operator is Russian.
Play Billing country is queried afresh; locale, SIM and VPN exit IP are not used as overrides.
