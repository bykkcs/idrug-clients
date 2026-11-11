# Telegram background recovery: diagnostic review

Archive: `C:\Users\bykk\Downloads\idrug-diagnostics-1790870269144.zip`.
Device: Pixel 9 Pro XL, SDK 37, versionCode 118,
versionName `2_0_85-alpha_21`. Archive timestamp: 2026-10-01 15:57:49 UTC.
Reviewed against local `iDrugConnections-googleplay` source. The archive has no
APK/source digest, so matching versionCode alone does not prove binary identity.

## User's decisive clarification

Enabling VPN while Telegram is in the foreground connects immediately. The delay
occurs after switching away from Telegram and returning, and after screen lock.
The primary investigation is idle/existing-flow recovery, not initial VPN startup.
IPv6 remains a secondary hypothesis. Screen-off-only recovery cannot explain or
fix the entire report because it also happens with the screen on.

## Evidence and limits

- Last start: 15:36:06.985 UTC. Xray ready 15:36:07.149, TUN established
  15:36:07.631, HEV ready 15:36:07.632, final ready 15:36:07.649.
  These prove local component startup, not remote MTProto delivery.
- Report download/upload bytes are 110627469/7268349. In the local HEV path,
  `ConnectionController.traffic → IDrugVpnService.getStats → HevTunnel.traffic`
  obtains native TUN statistics. They are NOT UID statistics. Runtime-profile
  `uid_rx_bytes`/`uid_tx_bytes` are different counters. Neither attributes traffic
  to Telegram or proves every flow is healthy.
- `network.validated=true` is obtained from the process's `activeNetwork`;
  `vpn_transport=false` in this report. It does not validate VPN/MTProto reachability.
- Runtime profile has 3600 samples, but packet/TCP/DNS/Reality activity counters
  are zero even while bytes grow. These fields cannot identify a stalled flow.
- 523 log lines contain 250 bare `event=failed` and 80 `DNS_FAILURE` events.
  They are not reliable counts of actual failures. Redaction retains `failed`
  but not its boolean value or DNS address-family counts. The resolver message
  `network DNS result ipv4=... ipv6=... failed=false` can become `failed`.
  The current journal classifier already excludes `failed=false`; that does
  not repair the separate exported text redactor or historical journal entries.
- The burst at 15:50:26–15:50:40 UTC occurred with `interactive=true` in nearby
  runtime samples. There is no foreground-app or fresh MTProto-delivery marker.
  It cannot be assigned to deep sleep or Telegram solely from this archive.

## Relevant source behavior

1. `ipv6_dns=true` logs the preference, not effective TUN IPv6 capability.
   Public IPv6 routes additionally depend on `supportsIpv6Egress()`, which performs
   a TLS check through the health SOCKS inbound to Cloudflare IPv6. That endpoint
   is not a test of Telegram DC reachability.
2. Xray TUN always retains address `2001:db8::2/128` and `fc00::/96` for previously
   issued fake-IP addresses. Disabling IPv6 DNS is not strict IPv4-only mode.
   Android allows a family when any address/route/DNS of that family is added;
   absence of its public routes may allow traffic to fall through to underlying
   networking. Reference: https://developer.android.com/reference/android/net/VpnService.Builder#allowFamily(int)
3. AWG has a separate Builder path populated from its configuration; it does not
   share the Xray IPv6-DNS preference or HEV stack. Its addresses, DNS, AllowedIPs
   and conditional `allowFamily(AF_INET6)` must be assessed separately.
4. `refreshNetworkPathAfterWake()` schedules a physical-path refresh.
   `handlePathUpdate()` initiates recovery for network identity/transport/path
   changes. An unchanged Network does not establish whether existing TCP flows
   survived. This is a recovery blind spot, not proof of the incident's cause.
5. Xray socket defaults are keepalive idle 300 seconds, interval 60 seconds,
   TCP user timeout 12000 ms. HEV TCP I/O timeout is 300000 ms. These are different
   timers; none should be described as a universal 12-second recovery guarantee.
   AWG is not governed by Xray TCP socket options.

## Next experiment

Keep profile, routing, MTU, IPv6 setting, network and Telegram client fixed.
Compare fresh Telegram foreground → switch away for 30/120/300 seconds → return,
then repeat with screen lock. Record a local timestamp when the connecting label
appears/disappears and verify fresh payload delivery without sending messages.

Compare fresh TCP reachability through the actual VPN with the existing flow's
read/write/retransmission/closure behavior at return. A successful fresh probe
does not prove an existing MTProto session is healthy. Avoid the excluded app UID,
protected physical sockets, or a forced-proxy health inbound as substitutes for
Telegram's real routing path. Separate IPv4/IPv6 outcomes and preserve bounded,
allowlisted reason codes; do not export destinations, credentials or chat data.

If fresh connections work but existing ones stall, investigate stale-flow
termination/recovery and idle NAT state. If fresh connections fail by family,
run strict IPv4-only as a separate A/B build. Do not change MTU and IPv6 together
or restart every VPN connection on every unlock.

## Checks performed

- Read archive metadata, complete log stream and runtime sample transitions.
- Inspected Xray/AWG TUN construction, counters, redaction, socket policy,
  screen-state monitoring and network recovery.
- `bash scripts/test-hev-timer.sh`: passed all timer/maintenance/shutdown groups
  with address/undefined-behavior sanitizers and affected-unit syntax checks.
- `bash scripts/test-hev-lwip-timer.sh`: passed real lwIP idle, ACK, retransmission,
  FIN retry, refused-data and TIME_WAIT checks.
- ADB device discovery did not return; terminated only the agent's `adb devices`
  command. No device restart, app force-stop, installation or user data changes.

No application source behavior changed, APK produced or release published in
this diagnostic pass. Root cause and physical Pixel recovery remain unconfirmed.
