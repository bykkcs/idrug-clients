# Telegram idle recovery test candidate 119

User confirmed: immediate connection when VPN is enabled with Telegram open;
long reconnect after Telegram has been backgrounded or screen has been locked.
Baseline archive and uncertainty are recorded in `telegram-background-review-20261003.md`.

This is a candidate mitigation for idle transport/NAT expiry, not a confirmed
root-cause fix. A physical Pixel foreground/background test is still required.

## Changes

- Xray default TCP keepalive idle: 300 → 30 seconds, interval: 60 → 10 seconds.
  Existing 12000-ms TCP user timeout is retained. Positive explicit profile
  overrides and explicit keepalive disable are retained. Separate XHTTP download
  transports receive the same policy; UDP-only transports remain untouched.
- AWG runtime configuration gets `PersistentKeepalive = 25` on endpoint peers
  lacking that setting. Explicit values including 0 are preserved. The stored
  profile, addresses, DNS, routes, keys, obfuscation and MTU remain unchanged.
  This follows the NAT-persistence mechanism documented by WireGuard:
  https://www.wireguard.com/quickstart/#nat-and-firewall-traversal-persistence
- Exported logs preserve allowlisted `failed=true/false`, IPv4/IPv6 result counts
  and sleep duration. Successful DNS results no longer export only `failed`.

No automatic VPN-wide reset on unlock, persistent wake lock, IPv6 disable, MTU
change, account API change or new third-party traffic probes were introduced.
More frequent keepalives may increase background radio/battery use. They cannot
guarantee execution while Android suspends the device. TCP user timeout does not
impose a universal deadline on application-level MTProto response time:
https://man7.org/linux/man-pages/man7/tcp.7.html

## Reproduce build

```
JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 ./gradlew \
  :ui:testGoogleplayUnitTest :ui:assembleGoogleplay \
  -I scripts/release-unit-tests.init.gradle \
  -PidrugconnectionsVersionCode=119 \
  -PidrugconnectionsVersionName=2.0.85-alpha.22-idle-test
```

The version override is local to this invocation; stable version properties
remain unchanged. This is a Googleplay release-like variant, not a Play release.
No publication or device installation is authorized by this test handoff.

## Field check

Use the same Pixel, subscription, Telegram client and mobile network. Reconnect
VPN once after installing to apply socket settings. Check foreground → another
app for 30/120/300 seconds → Telegram, then screen lock for 2 and 10 minutes.
Verify fresh content, not only disappearance of the connecting label. Repeat
Xray and AWG separately. Record Moscow timestamps and export diagnostics if the
stall remains. A failed result must not be called fixed or hidden by forcing
Telegram/VPN to restart.

## Completed verification

- Exact Googleplay variant: 347 unit tests, zero failures/errors/skips.
- `assembleGoogleplay` and `lintVitalGoogleplay`: successful.
- APK signature v2/v3 verification and `zipalign -c -P 16 4`: successful.
- Artifact: `/mnt/c/Users/bykk/Downloads/iDRUG-119-telegram-idle-test.apk`.
- SHA-256: `46650262c15d44022341084cffd4526bf7d08a0fac703caef848d98027c493de`.
- Local Android debug signing certificate SHA-256:
  `8585a4ba237582a690af821c0834fa59ecd87195c1a7a7940929f83423dc5408`.
  This differs from the older locally release-signed 118 certificate and from
  Play app signing. Do not uninstall the user's app automatically to work around
  an update signature mismatch. No device installation or publication performed.
- Physical Pixel/Telegram recovery and battery impact remain unmeasured.
