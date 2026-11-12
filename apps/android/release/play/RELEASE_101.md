# 2.0.82-alpha.4 / 101

Package: `pw.idrug.connections`; Google Play variant; arm64-v8a.

## Included

- Xray-core and libXray upgraded to v26.9.9 (core is an upstream pre-release).
  Go 1.27.1, libXray API v3; custom DNS and transport lifecycle patches retained.
- Quick Settings re-reads VPN state whenever shown. Only CONNECTED is active;
  transitions no longer use STATE_UNAVAILABLE. Controller completion publishes
  the final state after clearing its pending command.
- Config tests use actual HTTPS traffic, not ICMP/TCP endpoint reachability.
  Positive milliseconds mean a fresh, certificate-verified response from
  `https://www.gstatic.com/generate_204`, status 204, empty body. Redirects and
  HTTP errors fail. This is HTTPS round-trip latency, not ICMP RTT or bandwidth.
- Xray probes run a separate process and local SOCKS core with all test traffic
  forced through the selected outbound. Bootstrap sockets/DNS bind to a physical
  Android Network. No changes to the active VPN core, no direct HTTP fallback.
- AmneziaWG probes use the same pinned v3.1.20260814 engine in a private userspace
  netstack. The HTTPS/DNS packets are encrypted by the selected AWG configuration.
  Android trusted root certificates are supplied to the Go TLS client.
- Per-config results: no sharing between users/keys/transports on the same host.
  Old endpoint-only results are invalidated via a new cache key.
- Serial, user-requested probes with timeouts; no periodic background checks.
  Starting/switching a VPN cancels the sweep and terminates its disposable process.

## Safety and limitations

- A successful probe confirms the specified HTTPS exchange at that moment, not
  every destination, UDP, app routing, TUN path, or future network conditions.
  Failure of the test destination itself can produce No response.
- The active AWG config is tested over its existing Android VPN network, never
  through a second socket that could make its peer roam. This requires a matching
  active config and a default route for the address family tested.
- A different AWG config sharing the active AWG private key is not probed while
  connected; it returns No response rather than disrupting the active tunnel.
  Disconnect AWG to sweep those profiles. Different keys can be tested separately.
- Unsupported configurations do not fall back to ping or direct traffic.
- No physical-device/SystemUI validation was possible in this environment.
  Before rollout, install the packaged APK/internal-test build and check tile
  start/stop, Xray/AWG valid and invalid credentials, cancellation and a sweep
  while connected.

## Validation

- Googleplay compilation, JVM tests, lintVital passed before packaging.
- Native `go test -race . ./xray ./controller ./dns` passed.
- libXray API v3 and share conversion tests passed; core DNS/FakeDNS,
  socket protection and XHTTP/gRPC lifetime race tests passed on v26.9.9.
- Generated Android configurations passed the native routing and lifecycle
  regression suite after migration away from removed `proxySettings`.
- All 33 exported Android configuration fixtures passed Xray 26.9.9 config validation.
- New native AWG fixture uses two real encrypted peers and HTTPS: success,
  HTTP 503 rejection, untrusted TLS rejection, denied socket binding rejection.
- Final signing, ELF alignment, full lint and artifact results are recorded in
  the packaged build log; the packaging script verifies the production signer.

Sources under `scripts/xray-patches/awg_probe*`,
`engine/data/network/ConfigurationProbe*`, `ProbeHttp`, `ActiveAmneziaProbe`.
The handoff includes `native-sources-2.0.82-alpha.4-101.tar.gz` with the modified
core, wrapper, patches and native build sources. This is a new source snapshot;
the previously published release-94 source archive does not correspond to 101.
To build the extracted wrapper directly, replace its absolute core path with
`go mod edit -replace github.com/xtls/xray-core=../xray-core`.
