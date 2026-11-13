# Telegram recovery audit — 2026-09-30

## Verdict

The reported Pixel/Telegram stall is NOT confirmed fixed in candidate 118.
This is not a claim that candidate 118 reproduces the stall: the exact Pixel
case could not be tested on that candidate. Do not close this defect or use the
Redmi smoke result as a release-wide recovery guarantee.

## Artifacts and boundaries

- User archive: `idrug-diagnostics-1790774152596.zip`, Pixel, version 117.
- Live comparison: `idrug-pixel-network-comparison-20260930.log` plus separate
  app-UID recordings for iDrug and Incy. These are a different session from the ZIP.
- Candidate: `iDRUG-118-network-qa.apk`, installed on Redmi Note 5.
- Pixel is connected over USB. Installing candidate 118 with `install -r`
  failed with `INSTALL_FAILED_UPDATE_INCOMPATIBLE`: installed Play splits and
  candidate use different signing certificates. Existing data were preserved.
- Pixel was keyguard-locked when autonomous candidate testing started.

## ZIP observations (Moscow time)

At 16:14:31.844 NETWORK_LOST was recorded. Stack stop/rebuild began at
16:14:32.853, startup at 16:14:32.890, TUN establishment at 16:14:33.086,
and NETWORK_AVAILABLE at 16:14:33.257. A later explicit service stop/start
appears around 16:15:40–42.

`VPN_READY` preceding `NETWORK_AVAILABLE` does not prove that no physical
network existed during startup: service monitoring is registered after core/TUN
startup, and Android subsequently delivers initial callbacks for existing networks.
The ZIP lacks physical network IDs, readiness snapshots and generation IDs needed
to distinguish this from a genuine early recovery race.

The 1581 DNS_FAILURE events are not a valid DNS-failure count. The classifier
matches the substring `fail`, including the successful resolver message
`network DNS result ... failed=false`. Actual DNS errors must be measured separately.

Runtime packet/socket/DNS counters remain zero while UID byte deltas grow.
These counters cannot establish which MTProto flow stalled. A historical native
process exit at 11:29:57.630 is separate from the 16:14 incident; attribution to
this recovery defect would be unsupported.

## Live comparison observations

At 16:40:44.598 a new VPN agent 174 was registered with iDrug owner UID 10421.
It subsequently advertised underlying networks 175, 176 and 177 following
physical cellular loss/reappearance. Thus complete absence of underlying-network
updates is contradicted by the live system log. Updates alone do not prove that
old application TCP flows are reset or that Telegram successfully reconnects.

## Candidate 118 source audit

- Full Xray/HEV rebuild on a changed physical network is already implemented.
- Network refresh is debounced by 1000 ms.
- Network eligibility requires non-VPN + INTERNET, not usable LinkProperties,
  NOT_SUSPENDED or successful validation. VALIDATED influences ranking only.
- A readiness change on the same selected network need not cause another rebuild.
- LinkProperties changes invalidate DNS cache but do not schedule path recovery.
- `SelectedNetworkBinding` has atomic generation-checked `protectAndBind`, but
  the service's Xray `protectSocket` does not use that method. It independently
  protects, snapshots and performs best-effort binding, returning success even
  with no selected physical network or an optional bind failure. This is a
  race/fallback audit concern, not a proven cause of this Telegram stall.
- Preserve OEM-compatible optional binding behavior when designing a fix;
  blindly making every native bind rejection fatal is unsafe.

## Candidate 118 Redmi smoke

Telegram X (`org.thunderdog.challegram`) was foreground. USB remained available
through the fault injection. Wi-Fi was disabled at 16:55:37.125 and enabled
at 16:55:52.831 in a finally block. Telegram displayed `Ожидание сети…` offline.
The new Wi-Fi agent registered at 16:55:57.113; the VPN advertised it at
16:55:59.164. At 16:56:03.918 the wait indicator was absent and remained absent
in subsequent samples. A later hierarchy explicitly belonged to Telegram X
and contained no connecting/waiting indicator. Neither app was force-stopped;
iDrug PID remained 5450.

This is a limited PASS for visible recovery after a Wi-Fi outage on Redmi 118,
not proof of fresh MTProto payload delivery, LTE handover, the Pixel Telegram
fork's behavior, or equivalence to Incy. Log:
`idrug-118-redmi-recovery-20260930.log` in Downloads.

## Required closure tests

1. Preserve the same Pixel subscription, profile, routing rules and Telegram fork.
   Install a compatible 118 build via the same Play signing path, or explicitly
   approve a clean replacement and restore identical settings.
2. Capture callback arrival, physical network identity, capabilities, usable
   LinkProperties, socket selection generation, core generation, advertisement
   success and actual end-to-end readiness as separate structured events.
3. Repeat Wi-Fi→LTE, LTE loss/return, brief total outages and screen-off recovery.
   Keep Telegram alive; distinguish disappearance of its wait label from fresh
   payload delivery. Do not send messages without separate user instruction.
4. Repeat the same matrix with Incy and the same profile. Do not mix timestamps
   from different sessions or substitute a shell protected request for app traffic.
5. If reproduced, implement and unit-test a recovery state machine rather than
   add another arbitrary delay. Validation cannot be an unconditional permanent
   gate: networks with blocked Android validation need a bounded, explicit policy.
6. Include a regression proving the actual service socket path rejects stale
   generations; current helper-only tests do not prove service integration.

No application source changes were made during this diagnostic pass.
