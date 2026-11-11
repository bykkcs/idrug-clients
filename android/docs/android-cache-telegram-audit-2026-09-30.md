# Tunnel list and Telegram diagnostics audit — 2026-09-30

## Evidence

- Tunnel list: `C:\Users\bykk\Downloads\idrug-diagnostics-1790757270994.zip`.
- Telegram: `C:\Users\bykk\Downloads\idrug-diagnostics-1790708477076.zip`.
- Both reports identify Android version code 117, Pixel 9 Pro XL.
- Inspected release: `iDRUG-117-family-conserved.aab`, SHA-256 `4ba4e9a6af0513cc4b6d95d849dd1f9050aa257be8a98e63751d76e9138dfacc`.
- Current source contains September 29 changes absent from that September 27 AAB. Version code alone cannot uniquely identify a rebuilt binary.

## Confirmed defect in the inspected release: cached profiles hidden

DEX inspection shows the cache-loading path uses a null account owner and null subscription URL when the session is logged in but the account snapshot has not arrived. Stored account identity is used only when logged out. Account visibility filtering then hides saved official profiles until account loading completes. This is a visibility defect, not demonstrated deletion of persisted profiles.

The first archive records Wi-Fi changing to cellular at 11:34:21.681 Moscow, followed by application traffic at 11:34:22–24. VPN_START is later, at 11:34:27.516. The handover can extend the account-response wait; the ZIP does not contain cache-load or list-render events to prove the precise UI timing.

Current source already uses `verifiedCachedAccountSession` when the snapshot is absent, requiring the stored token fingerprint to match the current session. Do not bypass this protection: exposing another account's saved official profiles would reintroduce account-mixing behavior. A legacy cache without a fingerprint needs successful online confirmation before reuse.

Verification: `:ui:testDebugUnitTest` with `CachedAccountSessionTest` and `AccountSubscriptionAccessPolicyTest` completed successfully. This verifies the focused policies, not device-level UI recovery. No new release or deployment was performed during this audit.

## Telegram: cause not established

User confirmed restarting only Telegram restored connectivity, without restarting iDrug/VPN. This supports a stuck Telegram connection or an individual stale tunnel flow; it does not distinguish them or prove that the VPN engine is healthy in every respect.

The archive records physical-network loss at 21:58:29.217 Moscow and a VPN stop/start at approximately 21:58:30, followed by tunnel readiness at 21:58:31–32. DNS_FAILURE events follow. Another VPN switch occurs at 22:01:14.007, with two tunnel-establishment sequences before export at 22:01:17.072. The exact moment of Telegram's restart is not annotated, so none of these events can be assigned as the cause of its symptom.

Do not deploy speculative engine timeouts or restart the tunnel on every screen wake based on this evidence.

## Diagnostic gaps to address separately

- `processUptimeMs` currently exports `SystemClock.elapsedRealtime()`: device uptime, not process age. Rename or track actual process start.
- Sanitization reduces substantive messages to `failed`/`redacted`; retain structured allowlisted phase, error class, failure code, duration, and network generation without exposing tokens, subscription URLs, or private identifiers.
- Native flow counters are zero despite real UID traffic. Unsupported counters must not be interpreted as absence of traffic.
- Add debug-only cache-load start/end, account-refresh start/end, and list-state count events; avoid per-recomposition logging.
- Add debug-only network-generation and tunnel-rebuild reasons, plus a user reproducibility marker to correlate Telegram recovery with tunnel events.

No ANR is demonstrated. Unchanged aggregate GC counters are insufficient to rule out all rendering or GC delays.
