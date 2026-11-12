# Pinned Xray Android corrections

## Streaming traffic probes (release 102)

`traffic_probe.go` and `traffic_probe_wrapper.go` add an isolated, streaming
HTTPS batch probe: at most 32 configs/core, 8 workers, 4 seconds/request. They
reuse upstream outbound selection/namespacing, force each HTTP dial through its
own outbound, reject redirects/non-204 responses/untrusted TLS, and publish each
raw duration before batch cleanup. Android supplies trusted roots and applies
the presentation-only divisor 3.3 exactly once. No ICMP values are fabricated.
The active VPN remains in a different process. `traffic_probe_test.go` verifies
same-endpoint credential isolation, failure handling, streaming and concurrency.
AmneziaWG uses a 4-second HTTP limit and Kotlin limits concurrent stacks to two,
serializing reused private keys. Existing active-key roaming protection remains.

## Core integration

`../build-patched-xray.sh` rebuilds the application's arm64 AAR from libXray
v26.9.9, commit `50b95979f5db551bd273165cf469e5daaf791341`, and Xray-core
v26.10.21, module `v1.260327.1-0.20261021115930-1b1647cd9ddf`.
The Android invocation uses libXray API v3 (`runXray`, `xrayJson`). DNS forwarding
uses `streamSettings.sockopt.dialerProxy`; the removed `proxySettings` is not emitted.
The script verifies the
wrapper archive SHA256 and Go module checksums. It changes no global Go settings
or installed tools; Go 1.27.3 and gomobile/gobind come from the pinned module.

The Android service calls `LibXray.enablePersistentFakeDNS()` before first start.
`persistent.go` retains at most two pools of at most 65,535 entries each. A new
core attaches the same initialized holder before starting listeners. Core close
does not destroy the pools, including a failed replacement or validation-only
instance. Configuration changes may not resize, replace or evict retained pools;
the builder always includes the fixed IPv4 and IPv6 pools for cached-IP reversal.
Normal LRU eviction is unchanged. Mappings intentionally last for the process,
including explicit disconnect; persistence after process death is not provided.

`core.patch` also makes TCP and UDP external-controller rejection fail the dial
before connect/send and closes a partially started core before returning its
startup error. All physical network selection/protection/binding and HEV
generation turnover remain owned by the Android service.

`network_wrapper.go` and `network_resolver.go` add `LibXray.setNetworkDNS`.
Android resolves through the service-selected physical `Network`, using the
bounded, cancellable DnsCache path. Go receives all IPv4/IPv6/DNS64 addresses
through an in-memory DNS stream; it can retry endpoint addresses and use family
fallback. No physical port-53 socket or local DNS listener is added. An absent
physical network fails the query, without recursing into the VPN DNS server.
The existing `setDNS` API remains available for compatibility but is no longer
used by the application. Native-to-Android callbacks are limited to four across
core generations; caller cancellation never waits for an uninterruptible JNI
callback. Network-generation checks prevent old answers entering the new cache.

The builder now uses `IPOnDemand` with FakeDNS followed by two real DoH
resolvers. A dedicated inbound tag routes real DNS queries to the proxy before
all traffic rules. `IPIfNonMatch` would not fix this topology: the final default
rule matches before Xray can try its DNS-dependent second pass. `dns.patch`
also preserves an actual destination IP when route-only sniffing supplies a
different routing domain, avoiding a redundant or inconsistent second lookup.

`dns.patch` and `dns_runtime.go` close DoH HTTP/2 connections and cancel requests
and pending dials when their core closes. The pinned upstream DNS `Close` is a
no-op. Without this correction, adding real DNS could retain an old generation
through a network or profile change. `dns_runtime_test.go` checks both active
requests and late connection publication with the race detector.

From the repository root:

```sh
./gradlew -I scripts/release-unit-tests.init.gradle :ui:testReleaseUnitTest
bash scripts/build-patched-xray.sh test
bash scripts/build-patched-xray.sh android
bash scripts/build-patched-xray.sh validate /absolute/path/to/generated-config.json
```

The host tests run the actual pinned core with Go's race detector. They resolve
one domain to IPv4/IPv6 once, then use cached synthetic addresses through SOCKS
across 18 configuration replacements. An echo backend is reachable only through
the original domain's routing rule, so a lost/wrong mapping cannot pass. They
also cover old-session closure before turnover, rollback after malformed JSON
and a partially started listener failure, and concurrent validation construction.
Dialer tests cover rejection and success for TCP/UDP and inspect Linux TCP socket
options to verify the requested 300/60-second keepalive settings.

`routing_dns_test.go` consumes actual Kotlin-generated configs from
`ui/build/generated-xray-configs` (the JVM test command above generates them).
It reproduces the old CIDR failure under AsIs and IPIfNonMatch, then exercises
IPv4/IPv6 FakeDNS routing, global mode, DNS-hijack-off, HTTP sniffing of a cached
real IP, proxied HTTP/2 DNS failover, and TCP/UDP DNS queries for A, AAAA, SVCB,
HTTPS, TXT and SRV. External proxy and DNS provider endpoints are local fixtures;
the tests do not contact public websites. `network_resolver_test.go` covers full
address preservation, DNS64 answers, first-address failure and cancellation.

These host tests do not measure Android routing, radio activity or battery usage.
The script serializes all modes with a file lock and atomically replaces the
generated AAR only after a successful build. Gradle consumes this build artifact;
the original `ui/libs/libXray-26.7.28.aar` is preserved.

`transports.patch` and the runtime transport helpers retire process-global gRPC
and XHTTP pools on stop. They reject lookups from a retired core, cancel detached
HTTP requests, close TCP/UDP sockets and wait for pre-connect callbacks to finish.
Concrete socket wrappers retain TCP splice and UDP OOB/batching capabilities.
Atomic core/client state and synchronized response publication make that close
boundary safe. The upload writer captures its length before asynchronous buffer
handoff, avoiding reads of already-recycled storage.

The full transport suites also run without the race detector. The transport
race run targets the new `TestIDrug*` regression tests. Broad upstream TLS/QUIC
server tests race a server-side OCSP certificate refresh and a test-local
boolean, reproduced in the unmodified pinned source. Neither code path belongs
to the Android client. All new lifetime tests run with the race detector; all
upstream integration tests still run normally.

The baseline reproduction command, run in the untouched module-cache directory
`github.com/xtls/xray-core@v1.260327.1-0.20260728075948-5ca6f4b7d4dc`, was:

```sh
GOTOOLCHAIN=go1.26.3 go test -race ./transport/internet/splithttp -run '^Test_ListenXHAndDial_QUIC$'
```

It reported certificate refresh at `transport/internet/tls/config.go:90` versus
handshake lookup at line 253, and `serverClosed` accesses in the QUIC test.
The final script's focused race checks and complete ordinary transport suites
passed; no server certificate or test-fixture workaround is included.


## October 27 stability corrections (candidate 133)

`activity-timer-lifetime.patch` removes synchronous Periodic.Start/callbacks
from ActivityTimer's mutex and rejects retired check owners. The baseline
concurrent SetTimeout test captured a recursive mutex deadlock; the corrected
checks preserve the original timeout cadence and cannot consume a newer
owner's activity or resurrect a closed timer.

`udp-listener-exclusive.patch` reserves ephemeral UDP endpoints exclusively.
The default listener previously set SO_REUSEPORT even for port zero, allowing
two live SOCKS UDP associations to bind the same address. Kernel reuseport
hashing cannot observe their per-association expected source filters, causing
silent packet loss. Fixed, explicitly configured listener ports retain their
existing reuse behavior. Linux regression tests inspect the real socket
option, attempt a conflicting bind and allocate 256 simultaneous endpoints.

Additional current tests cover TCP/DoQ DNS cancellation and owner lifetimes,
resolver alias installation, DNS publication ordering and waiter cancellation,
XHTTP/gRPC drain versus active streams, Hysteria owner retirement, UDP dispatch
cancellation, burst-observatory physical-network epochs and config expansion
bounds. See `docs/XRAY_STABILITY_20261027.md` for the evidence and limits.

`IDRUG_XRAY_SOAK_DURATION` and `IDRUG_TRANSPORT_SOAK_DURATION` enable Linux
endurance fixtures. They are opt-in tests, never timers in the Android product.
The current script runs all ordinary gRPC and split-HTTP tests; Hysteria race
coverage is the focused IDrug suite. Host tests are not Android power/radio or
OEM background-lifecycle measurements.
