# Dual-core experiment — not a production rollout

Branch: `feat/mihomo-core-choice`, based on website release 124 / commit 846cae4.
Test build: 125 / 2.0.87-mihomo-test, same production package/signing certificate.
Google Play and published website release are untouched.

## Architecture

- Settings select Xray or Mihomo for the next connection. Xray remains the default.
- One active `ProxyTunnelCore`; service owns Android TUN, HEV and lifecycle generations.
- First comparison deliberately retains HEV for both cores. Native Mihomo TUN is
  not yet integrated; this build cannot establish a battery advantage for that path.
- Both compilers read the same versioned Smart descriptor, with DNS/QUIC/IPv6,
  ad blocking, ordered user rules and Smart/global fallback.
- Mihomo AWG is an outbound in that same routing path, not another Android VPN.
- Configuration probes use the chosen core in the isolated probe process. Active
  AWG peer protection and serialized reused-key probes are retained.

## Native provenance and security

Mihomo v1.19.32: commit 88dcbf7f1614a67c3b36b848ee3592dfa92ada36.
The build verifies the upstream tar SHA256 and uses checked Go module dependencies.
The dedicated JNI library `libidrugmihomo.so` avoids collisions with Xray's
gomobile `go.Seq`/`libgojni.so`; native code is loaded lazily.
Every outbound socket needs the Android owner; protection failure aborts the dial.
Authenticated loopback proxy and forced-proxy health listener, no external API
controller, LAN listener, arbitrary YAML imports or subscription code execution.
Mihomo lifecycle closes listeners, connections and proxy resources; persists
fake-IP state before stop. Core selection does not create a second active tunnel.

## Experimental compatibility limits

VLESS (TCP, WS, HTTP Upgrade, gRPC, XHTTP), Trojan, Shadowsocks and AWG are the initial scope.
Proxy chains, separate gRPC authority and explicit TLS version bounds currently fail clearly
with an Xray-only message. Split XHTTP downlink is also rejected in this prototype.
Firefox 148 and Safari 26.3 specifications are backported from the same pinned
uTLS source used by Xray: refraction-networking/utls
v1.8.3-0.20260301010127-aa6edf4b11af. The patch preserves Firefox's hybrid/classical
keyshare reuse. Both fingerprints and Chrome 133 passed TCP/UDP against Xray 26.9.9
REALITY (which rejects old ClientHello without the hybrid group). REALITY explicitly
keeps X25519MLKEM768 enabled. Classical fingerprint choices remain classical; they
cannot make an incompatible modern server accept an old ClientHello.
Additional protocols, per-profile override and native Mihomo TUN are not implemented.
Never claim full compatibility or better battery without device results.

## Release gates

Run release host tests, native `bash scripts/build-mihomo.sh test`, APK signing,
16-KB ELF checks and on-device start/stop/switch/DNS/Smart/recovery regressions.
Compare release builds on the same device/server/transport with controlled traffic
and debug profiling disabled. Separate core-only and complete-datapath comparisons.
Keep battery/CPU results distinct from throughput. No automatic public rollout.

Mihomo is GPL-3.0: preserve notices and provide corresponding source/build scripts.
Review the full application's distribution/licensing obligations before production.

## Reproducing the integration suite

`IDRUG_MIHOMO_FIXTURES=/absolute/temporary/fixtures ./gradlew --max-workers=1
-I scripts/release-unit-tests.init.gradle :ui:testReleaseUnitTest` emits optional
synthetic Kotlin compiler fixtures (no production keys). Then run
`IDRUG_MIHOMO_FIXTURES=/same/fixtures IDRUG_TEST_XRAY=/verified/xray
bash scripts/build-mihomo.sh test`.

The native race-enabled suite runs local Xray servers only on loopback. It verifies
bidirectional TCP payload and UDP/XUDP for 19 variants, config acceptance across the
Kotlin/Go boundary, 20 start/stop cycles, cleanup, rejected socket protection and
preservation of a healthy runtime when new config validation fails. TLS fixtures
use a temporary trusted test CA; public verification is not disabled in the app.

APK device results and limitations are tracked in `MIHOMO_QA_RESULTS.md`.
