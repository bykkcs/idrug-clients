# iDrug Connections 2.0.95 (137): test candidate

Baseline: Google Play 2.0.94 (136). No automatic Play publication or website replacement.

Changes:
- Connection quality is observed independently of reserve-profile selection. A failed diagnostic sample does not itself restart or relabel an established VPN as a fresh connection.
- Layered evidence distinguishes authenticated core/proxy HTTPS from an eligible, owned Android VPN Network probe. No physical-network fallback is used for VPN-path proof. Effective routing is unchanged. Xray normally excludes the app UID, so its report honestly remains CORE_PROXY / PATH_UNVERIFIED. Android API30+ uses ownerUid; API24–29 requires the prepared app, active native/TUN ownership, a non-empty configured interface address set and a unique matching visible VPN. Ambiguity remains inconclusive; no arbitrary VPN is selected. HTTPS is not UDP/IPv6 qualification.
- Existing failover confirmation, STOP generations, bounded recovery and crash-loop budgets remain. Provisional reserve connections still require confirmation.
- DNS query cleanup now finishes before its Job completes, including cancellation before dispatch; a joined retired query cannot still hold a permit.
- Controller waits suspend instead of sleeping threads; cancellation stops only the still-owned connection generation and performs bounded cleanup.
- Failed durable restart-intent writes reject new native starts. A failed STOP clear blocks local reuse, but durable erasure cannot be guaranteed if storage rejects all writes across a later process death.
- Connection screen displays scoped quality, an explicit rate-limited check action and up to five recent quality transitions retained for the application lifetime after disconnect. These events contain no profile names or credentials and are not persistent across process death.
- Failed subscription-refresh timestamp survives restart without replacing the last working payload; successful refresh or URL change clears the warning. No raw remote error/token is persisted in this marker.

Always-on and separate VPN-process IPC are deferred according to the Gemini implementation plan; manifest flags remain unchanged. They are not implemented by this release.

Build: use Release tasks (the old Googleplay task names no longer exist). scripts/verify-play-release.sh was corrected. Native Go/HEV sources and dependency versions are unchanged.

Signing: use the existing production keystore via IDRUG_KEYSTORE, IDRUG_KEYSTORE_PASSWORD, IDRUG_KEY_ALIAS, IDRUG_KEY_PASSWORD. Never create a replacement/debug key to disguise a missing release signature. Unsigned outputs are not installable client releases.

Validation results are recorded separately with the produced artifacts. Static Gemini approval means approval for a test build, not Android device or Google Play certification. No claim of improved measured battery consumption is made without matched device measurements.

Owner qualification: connect/disconnect/cancel in both Xray and AWG, repeated STOP during reserve switch, Wi-Fi/cellular handover, airplane-mode loss/recovery, screen-off/Doze, process death, split-app modes, IPv4/IPv6/UDP, failed subscription update and successful retry. Verify signature/version before installing; do not uninstall the previous client to bypass signature incompatibility.

## Executed JVM verification

The complete Release host suite passed: 520 tests, no failures/errors/skips. The earlier run exposed DNS completion-handler ordering (32 expected releases, 30 observed); production cleanup was moved into an atomic-start coroutine body with a finally barrier. The failing regression was preserved and a deterministic completion-barrier test added. These are JVM tests, not Android device/VPN or battery measurements. Final APK/AAB/lint/signature results are recorded alongside deliverables.
