# iDRUG Clients

Private source repository of the maintained Android and native Rust clients.

| Directory | Client | Imported version |
|---|---|---|
| `android/` | Kotlin / Jetpack Compose | 2.0.94, versionCode 136 |
| `desktop-rust/` | Rust / Iced, Windows 10/11 | 0.1.5 |

Current working sources imported on 2026-11-11, including uncommitted changes. Original directories are preserved; historical Git mirrors are backed up separately. This repository starts with a clean source import to avoid importing old caches and credentials.

## Android

Read `android/README-PLAY.md` and `android/AGENTS.md`. Install the declared JDK/SDK/NDK. Set SDK paths locally and supply `ui/google-services.json` using the checked-in example. Signing credentials come from local environment/Gradle properties and are excluded. The required AmneziaWG AAR and Gradle wrapper JAR are included; native patches/build inputs are in `android/scripts/`.

## Native Rust client

Read `desktop-rust/README.md`, `CONTEXT.md` and `packaging/RUNNING.md`. Runtime contains no Electron, Chromium, Node.js or WebView. Preserve the owner-controlled real VPN testing restriction.

Compiled cores and local Windows toolchains are excluded. Existing reproducible engine builder, dependency locks, probe source and manifest are preserved in `desktop-rust/engine-build/`. That existing builder uses Node.js only at build time. For packaging, provide pinned binaries using `tools/package-windows.py --cores-dir ...` and the documented Windows packaging toolchain. Original machine-specific defaults remain unchanged during this source import.

## Validation and exclusions

Source hashes are compared with originals; Git integrity and staged whitespace are checked. A redacted Gitleaks scan is reviewed: known matches are synthetic test credentials/settings-key comparisons. This import is not a new Android/Windows build or VPN test. Private keys, Firebase deployment configuration, personal diagnostic reports, caches and compiled releases are excluded. Preserve third-party license notices; privacy does not change upstream licenses.
