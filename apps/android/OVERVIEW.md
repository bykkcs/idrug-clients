# iDrug Connections for Android

> Сохранённый обзор до стандартизации репозитория. Актуальные инструкции —
> в [README.md](README.md), [docs/BUILD.md](docs/BUILD.md) и [docs/RELEASE.md](docs/RELEASE.md).
> Старые версии, пути и заявления о готовности требуют отдельной проверки.

> This directory is the separate **Google Play** project. Start with
> [README-PLAY.md](README-PLAY.md) or [the Russian release guide](release/play/README-RU.md).
> The historical overview below describes the source client; Play restrictions take precedence.

Production Android client for iDrug Connections.

- Material 3 Expressive interface built with Jetpack Compose
- Native Google/Firebase authentication and in-app account management
- Smart, Finland, and Germany locations with grouped XHTTP/TCP transports
- VLESS Reality/XHTTP, Trojan, Shadowsocks, and SOCKS5 proxy support
- Per-location split tunneling, DNS selection, and live VPN notifications
- One Android `VpnService` production path: TUN → HEV → Xray-core
- Stable in-place Xray reconfiguration for location, routing, and network changes
- Hardened ARM64 HEV packet frontend plus a small `libidrug.so` used only for
  bounded Clash YAML import

No kernel module is required: HEV and Xray run entirely in app userspace.

## Local setup

1. Install the Android SDK/NDK versions declared by the Gradle project.
2. Copy `ui/google-services.json.example` to `ui/google-services.json` and
   replace the placeholders with the Android client configuration from your
   Firebase project.
3. Create `local.properties` with your local Android SDK path if Android Studio
   does not create it automatically.
4. Run `./gradlew :ui:assembleDebug`.

`google-services.json`, local SDK paths, signing keys, build outputs, APKs, and
IDE state are intentionally excluded from version control.
