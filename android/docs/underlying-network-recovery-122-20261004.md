# Candidate 122: underlying network publication for native-owned TUN

## Defect

`SelectedNetworkBinding.advertise` previously skipped the Android
`setUnderlyingNetworks` call whenever `tunFd` was null. AmneziaWG transfers its
TUN descriptor to native ownership, so this condition does not mean there is
no live VPN. A continuity descriptor also retains the VPN during core replacement.

Candidate 122 skips publication only if **all three** ownership references are
absent: Java TUN, AWG tunnel, and continuity TUN. Existing network generation,
serialized restart and fail-closed continuity mechanisms remain unchanged.
No polling, wakelocks, new permissions or protocol settings were added.

## Evidence and limits

On Pixel/121, LTE loss at 17:10:06 and return at 17:10:26 left Telegram reporting
`network unavailable` despite AWG handshake at 17:10:32.138 and a validated VPN.
Telegram's Android effective blocking reasons were NONE in foreground. Restoring
Wi-Fi resumed traffic. The earlier per-app background-data restriction was a
separate issue, not a sufficient explanation of the reproduced failure.

On 122, two 20-second LTE-only interruptions recovered Telegram transport
without force-stopping either app (first received objects roughly two seconds
after data re-enable). An additional screen-off interruption also recovered
transport on activity resume. Secure keyguard interrupted visible UI acceptance;
after access returned, a separate Xray LTE-only 20-second interruption recovered
Telegram traffic in about seven seconds, without restarting either app. These results support the change
but do not prove every intermittent historical failure has been eliminated.

The top `vpn_management` capability cache may show older underlying networks;
use the actual NetworkAgentInfo in `dumpsys connectivity` to assess current
publication. Do not confuse the cache with a stale live route.

## Build

- Version code 122, name `2.0.85-alpha.25-underlying-recovery`.
- `testGoogleplayUnitTest`, `assembleGoogleplay`, `lintVitalGoogleplay` passed.
- 368 unit tests, zero failed/error/skipped.
- APK v2/v3 signatures and 16KB ZIP alignment verified; installed in place.
- Signed with local test certificate matching installed candidate 121, not a
  new production Play artifact. User data preserved.
- APK SHA256: `e03572d18bbcc4c5a531e35fb429d4c0d94fb648498aaca5b608d16bef2c250a`.

Detailed timeline, raw captures and before-image:
`/home/bykk/projects/idrug-recovery-121-review-20261004/retest/`.

Pending: real radio-level same-Network suspension, prolonged
screen-off/Doze and field LTE tests. No claim of complete release acceptance.
