# 2.0.83-alpha.5 / 102 — parallel traffic probes

Package: pw.idrug.connections. Xray/libXray remain pinned to 26.9.9.

## Changes

- Settings → About: app/build version, pinned Xray and AmneziaWG versions,
  privacy policy, terms, VPN disclosure, account deletion and support contacts.
  Version labels share the build's artifact version constants; no native core
  startup or network polling is needed to display them.
- Xray: one isolated native core per batch, up to 8 concurrent HTTPS requests.
  Each request is forced through its own namespaced outbound and credentials.
  No local SOCKS listener, per-profile managed-core startup, or direct fallback.
- Up to 32 configurations per batch; Binder payload at most 400 KB. Larger
  subscriptions are partitioned without dropping profiles or merging by IP.
- Results stream to the UI as soon as each request completes, before slow peers
  and batch cleanup finish. Each HTTPS request has a 4-second timeout.
- Displayed milliseconds are floor(raw HTTP milliseconds / 3.3), minimum 1.
  This is an HTTP-derived estimate, NOT ICMP RTT or a bandwidth measurement.
  Scaling occurs only after a verified TLS response, status 204 and empty body.
  Redirects, HTTP errors, TLS failures and failed credentials remain No response.
- AWG: up to 2 private stacks, with reused private keys serialized to prevent
  peer roaming. Active-AWG safeguards from 101 remain. Its active connection
  check runs alongside Xray, not before the Xray batch.
- Cancellation and VPN start/switch terminate only the disposable probe process.
- Old raw HTTP duration cache is invalidated. No periodic/background auto-probing.

## Verification and limits

- Native regression tests cover a real SOCKS-authenticated HTTPS path with valid
  and invalid credentials on the same endpoint, blackhole/no direct fallback,
  per-item parse errors, redirects/error statuses, invalid TLS, streaming a fast
  result before a slow timeout, 8-worker concurrency, managed-core exclusion.
- Local fixture: 24 HTTPS requests completed in 254 ms under the race detector.
  This demonstrates parallel execution only, not real-world VPN performance.
- Android tests cover scaling, payload partitioning and equality of the probe
  outbound to the production outbound, including socket policy and REALITY.
- Build reports include exact variant tests, lint, signing and 16-KB ELF checks.
- No on-device validation was available. Test in Play internal testing before
  rollout: mixed working/broken profiles, cancellation, active VPN, AWG key reuse.
- Availability means the selected HTTPS exchange succeeded at test time. It is
  not a guarantee for all sites/protocols, TUN routing, or future connectivity.
- Network response time, DNS and failed-server timeouts still determine wall
  time. More than 8 Xray profiles run in waves; AWG cannot always run in parallel.

Matching modified native sources are packaged in
native-sources-2.0.83-alpha.5-102.tar.gz. For a direct wrapper build after extraction:
go mod edit -replace github.com/xtls/xray-core=../xray-core

## About screen design/state review

- Before the change: HomeContent owns destination state; SettingsScreen owns
  deletion/VPN dialogs and its LazyColumn. The root Scaffold owns the flexible
  collapsing app bar, nested scroll and snackbar. Settings callbacks perform
  preference/diagnostic actions; legal actions only open a dialog or external URL.
- Requested behavior change: legal/product information moves to an About child
  destination. Root remains the navigation owner; Back and Up return to Settings.
- About owns one saveable disclosure selection and one LazyColumn. Root app bar,
  snackbar, predictive-back transform and destination state holder are reused.
- Versions are read-only, vertically stacked to support long values/font scaling.
  Colors, shapes, typography and spacing reuse Material/project settings tokens.
- Browser/mail-handler failure uses the existing root snackbar. Deletion keeps
  its existing confirmation and external request flow; it is never automatic.
- On-device visual/font-scale/predictive-back validation remains pending.
