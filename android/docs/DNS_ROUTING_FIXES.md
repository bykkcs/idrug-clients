# DNS and routing corrections

The Smart Routing failure occurred when FakeDNS restored a hostname but the
Xray router used `AsIs`. CIDR rules then received no real IPs, so unmatched
hostname traffic went direct. The fix uses `IPOnDemand`, real DoH resolvers,
and an explicit DNS-to-proxy routing rule. `IPIfNonMatch` is insufficient while
the final catch-all rule exists; native tests reproduce both failure variants.

## Runtime behavior

- A/AAAA DNS interception still returns FakeDNS addresses. Real lookups needed
  by IP rules skip FakeDNS and use the selected provider's two DoH endpoints
  through the proxy. They remain available when interception is disabled.
- HTTP/TLS/QUIC sniffing defaults to enabled. Existing explicit opt-outs remain
  respected. `routeOnly` preserves cached real-IP destinations; FakeDNS reversal
  still restores the domain for actual dialing. CIDR matching of real-IP traffic
  uses that actual IP, even if the sniffed domain has different DNS answers.
- The proxy hostname is retained. Android resolves it after physical-network
  selection and supplies every returned address to Go. Android handles the
  network's resolver pool and DNS64; a missing physical network fails closed.
- SVCB/HTTPS (64/65) queries receive immediate NOERROR/NODATA so address hints
  cannot bypass FakeDNS. TXT/SRV and other records are rewritten to the selected
  resolver and sent over TCP through the proxy, not directly to the app's
  original resolver. Provider selection remains Cloudflare/Google/AdGuard.
- Core shutdown cancels its DoH requests/dials and closes its HTTP/2 connections.
- Routing descriptor caching compares contents on each core-generation apply.
  Unchanged contents reuse String identity for the parser cache. Rule-change
  notifications also change for updates in the same millisecond or clock rollback.
- Opt-in diagnostics include the DNS policy and bootstrap result counts by
  address family, without adding domains, addresses or profile secrets.

## Verification

```sh
./gradlew :ui:testDebugUnitTest :ui:assembleRelease :ui:lintDebug
bash scripts/build-patched-xray.sh test
./gradlew -I scripts/release-unit-tests.init.gradle :ui:testReleaseUnitTest
```

Validated on 2026-09-11: debug tests passed (219 total, 3 release-only tests
skipped); release tests passed (219 total, none skipped); native regression
suites passed; debug and optimized release APKs built successfully. Android lint
reported 0 errors and 192 warnings. The invocation-only init script enables
release host tests without changing the application's normal variant setup.

The Android tests export real builder configurations under
`ui/build/generated-xray-configs`. Native tests run those configs against local
SOCKS and HTTP/2 DNS fixtures, with the Go race detector. They cover both fake-IP
families, CIDR misses, secure-DNS/cached-IP sniffing, global routing, disabled
interception, failed-primary DoH fallback, TCP/UDP record handling, resolver
cancellation, address fallback, and core shutdown.

Before shipping, exercise the affected sites on a physical device in Smart and
Everything-through-VPN modes, with browser secure DNS on/off, and switch between
Wi-Fi and cellular. Device-specific DNS64 and Private DNS behavior cannot be
established by host tests. No host-side test can recover a domain concealed by
external encrypted DNS plus ECH; those connections still depend on IP rules or
Everything-through-VPN mode. Real routing DNS depends on a working proxy and
can add lookup latency for IP-only rules. The SVCB/HTTPS policy intentionally
foregoes those records' hints/metadata while FakeDNS interception is enabled.

References: [Xray DNS](https://xtls.github.io/en/config/dns),
[routing](https://xtls.github.io/en/config/routing),
[DNS outbound](https://xtls.github.io/en/config/outbounds/dns.html).
