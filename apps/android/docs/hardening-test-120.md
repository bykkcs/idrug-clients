# Android security / performance candidate 120

2026-10-03. Local test build, not a Play/OTA release. No device installation,
uninstallation, server changes or publication performed.

## Scope and compatibility

- Package `pw.idrug.connections`, versionCode `120`, versionName
  `2.0.85-alpha.23-hardening-test`, arm64-v8a, minified Googleplay variant.
- Keep split routing, app exclusions, LAN bypass, MTU and current server/account APIs.
- User explicitly chose **no new Always-on/lockdown mode**. Whole-process death
  is therefore still not a system-enforced kill switch. This is an acknowledged
  product limitation, not silently advertised as fixed.
- Source backup before edits:
  `/home/bykk/projects/idrug-android-before-hardening-120-20261003.tar.gz`.
  This backs up project sources, NOT app data on a phone.

## Security changes

1. **IPv6 capture independent of egress probes.** `IDrugVpnService` always installs
   public IPv6 routes and the existing synthetic prefix. No startup TLS probe can
   cause IPv6 to fall through to the physical network. Disabled IPv6 is blocked
   in Xray before user/default rules; enabled IPv6 retains explicit routing rules.
   This also removes the synchronous connect/TLS test from TUN rebuilds.
   LAN ULA/link-local and apps explicitly outside the VPN remain outside its scope.
2. **Local proxy authorization.** `LocalProxyCredentials` issues a new 192-bit
   password and username per core owner. HEV and both Xray inbounds receive them;
   reconfiguration preserves them, a new core gets new credentials. Health probes
   use Xray's authenticated HTTP CONNECT support through a scoped OkHttp proxy
   authenticator. There is no process-global Java authenticator, no no-auth health
   escape hatch, and no credentials in diagnostic messages. Health UDP is disabled.
3. **UDP association source pinning.** HEV binds its actual UDP source before SOCKS
   ASSOCIATE and supplies its non-zero port. Pinned Xray rejects datagrams from any
   other source port, including one racing the first legitimate packet. An ordinary
   local app cannot bind the already-owned source. This is not protection against
   root/raw-socket access or compromise of this app's own UID.
4. **Profiles at rest.** AES-256-GCM with an Android Keystore key protects profile
   payloads, group copies, tokenized subscription metadata/index copies and the
   cached account subscription URL. AAD binds ciphertext to preference namespace
   and entry key. Existing plaintext values migrate on IO; encryption failures do
   not remove originals. Decoding failures do not overwrite ciphertext. Decrypted
   caches are bounded to 32 entries / 512K UTF-16 characters per wrapper.
5. **Session handling.** Cached JWT reads avoid repeated Keystore calls. UI guards
   compare against the current stored ciphertext/cache. A transient failure to
   decrypt a saved JWT no longer deletes it. Network cancellation remains
   cancellation, including when socket closure raises IOException.
6. Removed the unused `bcprov` runtime dependency. Its earlier CVE findings were
   not proven exploitable APK code; this removes the unnecessary dependency rather
   than claiming a verified remote exploit was patched.

### Storage migration caution

Build 119 does not understand encrypted profile values. Do not force-downgrade after
120 has migrated storage. Keep the app installed; a corrective newer build can
reuse its Keystore key. Uninstalling deletes private data/keys. The source backup
is not a way to recover deleted phone data. No promise of root-proof storage.

## Performance / power changes

- Account/auth calls have a 30-second overall deadline and cancellation through
  body consumption. Subscription refresh uses the same cancellation helper, a
  30-second per-call deadline and a 45-second operation budget across redirects.
  HTTPS-only redirects and permanent cross-origin removal of HWID/cache validators
  are retained. Shared backend HTTP calls no longer follow redirects automatically.
- Settings commits for IPv6, diagnostics, user routing mode and DNS run on IO,
  serialized by a mutex. Derived routing preferences use synchronous in-memory
  publication plus asynchronous disk write because the VPN service is in the same
  process. Account cache encryption/write moves off Main and rechecks the session.
- DIRECT keeps the older 300/60-second TCP keepalive defaults; proxied transports
  retain 119's 30/10 test policy and explicit overrides. AWG retains the default
  25-second PersistentKeepalive only when absent in the profile. Radio/battery
  impact of those remaining settings still needs an actual A/B test.
- Enabled failover backs off after healthy checks while screen-off: 60, 120, then
  180 seconds. Foreground checks remain 20 seconds, failed-check confirmation remains
  3 seconds. This trades idle probing for up to three minutes before an idle failure
  is first detected, plus request/retry time. It does not create wakeup alarms.
- Opt-in profiler samples at 2 seconds with screen+VPN, 10 seconds screen-off+VPN,
  30 seconds without VPN. First capture runs off Main; generation checks prevent
  an old task from rescheduling after disable/re-enable. No permanent wakelock.
- Exports state the real elapsed window, adaptive interval and unavailable native
  activity instrumentation instead of implying that every zero is measured idle.
- Journal permissions are set on creation/rotation rather than seven chmod calls
  for every event. Bounded journal/queue and fatal-event fsync semantics remain.
- HEV admits at most 1,024 sessions, or 256 on devices Android marks low-RAM.
  Existing sessions are not evicted: new TCP is reset / new UDP is rejected at the
  limit. This bounds nominal task stacks to 84/21 MiB, **not total process RSS**.
  The former per-packet LRU maintenance is unnecessary and removed. The lwIP initial
  UDP callback now handles rejected admission without repeatedly recreating a PCB.

## Reproduce verification

```bash
JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 ./gradlew \
  :ui:testGoogleplayUnitTest :ui:assembleGoogleplay :ui:lintVitalGoogleplay \
  -I scripts/release-unit-tests.init.gradle \
  -PidrugconnectionsVersionCode=120 \
  -PidrugconnectionsVersionName=2.0.85-alpha.23-hardening-test
bash scripts/test-hev-tcp.sh
bash scripts/test-hev-timer.sh
bash scripts/test-hev-read-failure.sh
bash scripts/test-hev-lwip-timer.sh
bash scripts/test-hev-udp-source-pin.sh
node scripts/test-local-proxy-security.mjs /path/to/pinned-xray-host-binary
bash scripts/package-hardening-test-120.sh
```

Host Xray binary was built from the existing pinned/patched core with Go 1.27.1.
All integration endpoints are loopback; no production nodes/users were probed.
Native scripts use ASan/UBSan. The UDP source test exercises real IPv4-mapped/IPv6
sockets. The lwIP test exercises real packet rejection, timer deadlines and PCB lists.

## Completed host build and artifact verification

- Final release-like Gradle build, unit tests and lintVital: SUCCESS (8m 35s).
- JUnit reports: 360 tests, 0 failures, 0 errors, 0 skipped.
- Five native ASan/UBSan test scripts and real pinned-Xray loopback security tests passed.
- Runtime dependency inspection: no Bouncy Castle provider dependency remains.
- Test APK: `/mnt/c/Users/bykk/Downloads/iDRUG-120-hardening-test.apk`.
- SHA-256: `ca659c5375b35fb0bd91fefbe76280502f147f9cf3285e518ab146c3ab91d7a2`.
- APK v2/v3 signature verified; local test certificate matches build 119:
  `8585a4ba237582a690af821c0834fa59ecd87195c1a7a7940929f83423dc5408`.
- ZIP alignment and all six native libraries passed the Play artifact checker
  (16 KB alignment, no W+X segments or prohibited installer markers).

## Device acceptance still required (not completed)

`adb devices -l` timed out after 8 seconds, so no live device measurements or install
were performed. Unit/native tests are not a battery benchmark or a complete Android
security penetration test. Real Android Keystore migration remains a device gate.

On an install signed by the same test certificate as 119, update without uninstall:

1. Existing account/profiles remain after upgrade and app restart. Manual profiles,
   external subscriptions, AWG private keys and selected routing settings still work.
2. Xray TCP, UDP/QUIC, DNS, direct exclusions and LAN; then AWG separately. Toggle
   IPv6/DNS/app routing with VPN active, check public IPv6 for ISP bypass while the
   destination is assigned to the proxy, not an intentional DIRECT rule.
3. Telegram after background use and 2/10 minutes screen lock; receive/send a fresh
   message, rather than checking only the Connecting label.
4. Slow/offline account/subscription refresh: previous cache stays visible, no stuck
   spinner, recovery after network returns, no stale response after account switch.
5. Compare power with 118/119 under equal signal, screen state and workload; start
   with diagnostics/failover off, then one feature at a time. Do not infer VPN energy
   from whole-phone charge percentage during mixed use.

Android skills guided explicit trust boundaries, cancellation ownership, release-like
verification and separation of host evidence from unmeasured phone battery effects.
