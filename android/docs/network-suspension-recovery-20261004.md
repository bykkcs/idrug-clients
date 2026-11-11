# Same-network recovery candidate 121

## Evidence and scope

Pixel capture on 2026-10-04: at 15:16:48.589 cellular network 122 became
unsuspended; at 15:16:48.597 telephony reported SUSPENDED -> CONNECTED.
The VPN was Germany AmneziaWG and its underlying network remained 122.
The retained application buffer does not contain the peer handshakes for that
window. This does not prove the native core stopped retrying.

Source inspection identified two omissions in IDrugVpnService:

1. NOT_SUSPENDED changes passed the capability fingerprint filter but never
   affected the recovery decision when Network and transports stayed unchanged.
2. A lost selected binding triggered recovery on the same network only for
   Xray, not AWG (relevant when loss/return coalesces inside the debounce).

## Change

- Remember suspension of the selected physical path across callback debounce.
- Exclude suspended physical networks from selection. Keep the existing tunnel
  while no usable path exists; rebuild after return, not during suspension.
- Reuse the existing serialized full-stack rebuild for both AWG and Xray/HEV.
- Apply the invalidated-binding check to both engines.
- Retire the interruption marker with the monitoring generation. Retired
  callbacks are still rejected by the existing callback identity check.
- No periodic probes, new wakelocks, server changes or routing-policy changes.
- VALIDATED remains a ranking signal, not a new mandatory connectivity gate;
  blocked Android validation endpoints alone must not prevent VPN use.

Android describes suspension as a temporary inability to transfer data while
network addresses and connections remain valid:
https://developer.android.com/reference/android/net/NetworkCapabilities#NET_CAPABILITY_NOT_SUSPENDED

## Verification

Eight new unit cases cover same-ID resume, short coalesced interruptions,
repeated healthy callbacks, unrelated networks, no selection, non-consuming
reads, teardown and replacement networks. These are policy tests, not proof
that Telegram recovered on the phone.

Build invocation:

```bash
JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 ./gradlew \
  :ui:testGoogleplayUnitTest :ui:assembleGoogleplay :ui:lintVitalGoogleplay \
  -I scripts/release-unit-tests.init.gradle \
  -PidrugconnectionsVersionCode=121 \
  -PidrugconnectionsVersionName=2.0.85-alpha.24-network-recovery
```

Before-image of the edited service and raw captures:
`/home/bykk/projects/idrug-telegram-logs-20261004/`.

## Device acceptance still required

Build completed successfully (6m 12s), 368 unit tests passed, zero failures,
errors or skipped tests; lintVital passed. APK v2/v3 signatures and 16KB ZIP
alignment verified. Test certificate matches installed candidate 120.
Installed candidate 121 on Pixel 9 Pro XL via `adb install -r`: Success.
No uninstall or app-data clearing. This is installation, not recovery acceptance.
Artifact: `C:\Users\bykk\Downloads\iDRUG-121-network-recovery.apk`.
SHA-256: `3e51d543cc9dd584fe70c4c9f22bd4512b6363fd785b2c12c4f39b5c238a28f1`.

Separately test AWG and Xray on LTE: brief and prolonged suspension with the
same network ID; airplane-mode loss/return; Wi-Fi/cellular change; lock/unlock.
Check new Telegram traffic without restarting Telegram or iDrug, not just the
VPN Connected label. Confirm one rebuild per interruption and no rebuild from
bandwidth-only callbacks. ADB data-disable tests do not reproduce radio-level
SUSPENDED exactly. Never report those as equivalent evidence.

This is a test candidate, not a published Play release or a claim that every
historical Telegram stall is resolved. In particular, loss during a new core's
startup and stalls without any physical-network event need separate evidence.
