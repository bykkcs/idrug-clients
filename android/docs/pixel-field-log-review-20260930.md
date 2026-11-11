# Pixel field diagnostics review — 30 September 2026

Source: Downloads `idrug-pixel-diagnostics-1790790025618.zip`.
Captured through an isolated local ACTION_SEND receiver, with no network
permissions. Receiver uninstalled after extraction; iDrug was not restarted.

Device: Pixel 9 Pro XL, SDK 37, arm64. Installed version 118 /
2.0.85-alpha.21. Archive does not identify the exact APK payload hash.

## Observations (Moscow time)

- Runtime samples cover 20:23:26–20:40:24, 854 samples.
- Initially cellular=true, validated=true, VPN=false. At 20:23:31,
  VPN=true. All remaining samples retain cellular/validated/VPN=true.
- Totals: VPN starts=1, network_available=1, network_capabilities=15,
  network_link_properties=1, network_lost=0, restart_network=0.
- UID traffic accumulated approximately 24.3 MB received and 16.5 MB sent.
  This is not proof of Telegram-specific fresh payload delivery.
- Java heap 17,264,480→14,141,328 bytes; native heap
  34,103,536→26,982,944 bytes; threads 50–71. This window does not
  demonstrate monotonic memory growth or certify leak absence.
- No crash or network-loss event appears in the exported application journal.
- Many messages are exported as the bare word `failed`. The export lacks
  enough context to attribute these to DNS, socket protection or TLS failure.
- The initial ready events precede the initial NETWORK_AVAILABLE callback
  by about 10 ms. Cellular was already validated at process start. This
  callback ordering alone does not prove the reported recovery race.

## Decision

This capture covers an LTE session but does not exercise physical-network
loss/return. The Telegram recovery incident remains unverified. A short
controlled loss/return and a fresh Telegram operation, with diagnostic
capture kept enabled, are needed to validate that incident. No configuration
or core fix is justified solely by the context-free `failed` messages.
