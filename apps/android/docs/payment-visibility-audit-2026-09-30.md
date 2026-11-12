# Payment visibility investigation — Redmi / APK 118 segments

Read-only diagnosis; no payment policy or application behavior was changed.

Confirmed production settings on Prague, resolved runtime `/srv/idrug/services/backend`: foreign payments disabled; only RU enabled. Inspected the current `app/api/play_routes.py` and read only the region configuration from SQLite.

The client queries Google Play BillingConfig country, then calls authenticated `/api/v1/app/android/play/visibility`. An invalid/missing country skips the server request and returns false. HTTP/parse/policy failures also collapse to false. HomeViewModel stores this false with `paymentVisibilityResolved=true`, so subsequent ordinary account refresh does not retry within that state. Consequently a transient failure and a legitimate denied region have the same UI result.

The country resolver explicitly has no logging/persistence; payment gateway has no debug visibility diagnostics either. Current app PID/system billing log inspection did not provide a country or response code. Production visibility route does not retain country history. Thus the actual country/result of the Redmi lookup is not established; do not claim it returned RU or a foreign country, or that sideloading necessarily caused failure.

Next narrowly scoped fix, if requested: explicit allowed/denied/unavailable result, safe debug-only stage/Billing response/HTTP status/policy reason diagnostics, and retry only on recoverable failures without showing unauthorized payment controls or visually oscillating the screen. Keep authenticated country-based server enforcement and fresh Integrity payment authorization intact. No fallback based on language, VPN egress IP or guessed geography.
