# Archived Mihomo integration

Removed from the Android runtime and distribution on 2026-10-27 at the product owner’s request. Xray owns proxy profiles; AmneziaWG owns AWG profiles.

These sources preserve the prior implementation and mixed-engine test evidence. They are outside all Gradle source sets. Native research patches remain under `scripts/mihomo-*` but are not dependencies of the app. No Mihomo library, JNI bridge, engine preference or probe path is shipped.

The old `proxyCore=mihomo` preference resolves to Xray without altering saved subscriptions, routing or configuration identities.
