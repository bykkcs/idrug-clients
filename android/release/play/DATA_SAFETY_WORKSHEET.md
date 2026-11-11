# Data safety and privacy worksheet — owner/server confirmation required

This is NOT a completed Play Console declaration. Classify collection/sharing against
the current definitions, including SDKs, service-provider exceptions and ephemeral
processing. Inspect Firebase project settings/server logs before final answers.

| Data/path | Observed Android behavior | Confirm before publication |
|---|---|---|
| Google sign-in | Firebase Auth; account ID, email, name, avatar; backend session | Provider roles, retention, deletion/revocation, SDK disclosures |
| Subscription/device | Server account, subscription state, device-management records; optional subscription HWID headers | Exact HWID fields/mode, backend retention and third-party provider recipients |
| Purchase | RU-only authorized external checkout; order ID and subscription status | Provider financial/order data; whether app collects purchase history; no card-data claims without audit |
| Push | Optional Firebase token, only after separate opt-in | FCM SDK data, server registration/channel/removal and payloads; no promotional checkout messages |
| VPN | Packets/DNS/destinations processed for user-selected VPN; endpoint sees outer device IP/connection metadata | Actual operator logging, retention, locations, third-party imported endpoints; distinguish processing vs storage |
| Routing | User-selected installed apps and rules are local | Verify no SDK/backend uploads app inventory; selected bypass traffic is outside VPN |
| Diagnostics | Local opt-in logs and explicit share/export | Verify redaction and export contents; user-selected recipient, no automatic crash-upload SDK presumed |
| Preferences/profiles | Local subscriptions, settings and consent | Include secrets handling, OS backup exclusions, uninstall behavior; do not equate uninstall with server deletion |
| Play country | One-shot Billing country used solely for payment eligibility; not stored by app | Backend must not log/profile/cache submitted country; no locale/IP substitutions |
| Play Integrity | On purchase attempt only; request hash, recognized app/licensing and device integrity | Google SDK disclosure; not a residency verdict; no integrity/country payload retained by iDrug |

Prepare accurate public Android privacy text covering:

1. Owner supplied **iDrug LLC / idrugllc@gmail.com**. Registered country/address and
   actual support fulfillment still need confirmation.
2. Data listed above, feature-specific purposes and which are optional.
3. Recipients/processors (Google/Firebase, iDrug infrastructure, chosen VPN/provider,
   payment provider, user-selected diagnostics recipient), geography where applicable.
4. Encryption in transit and local storage without claims stronger than implementation.
5. Retention periods for each server-side class; statutory exceptions and why.
6. How to request account/data deletion inside and outside the app, ownership verification,
   timeframe, subscription consequences and any legitimately retained financial records.
7. How to disable push/local logging and use imported profiles without an account.
8. Actual traffic-logging practices at YOUR servers separately from third-party profiles.

Do not publish this worksheet as the privacy policy. Unknown legal identity, retention
and server behavior cannot be filled in by inferring from Android source alone.
