# iDrug Connections — independent Google Play project

> Исторический документ RC 96. Актуальные инструкции: [сборка](docs/BUILD.md),
> [выпуск](docs/RELEASE.md). Версия определяется `gradle.properties`.
> Упоминания Праги ниже относятся к прошлому: сервер удалён и использовать его нельзя.

Current candidate: **2.0.77 (96)**, `pw.idrug.connections`, arm64, min API 24 / target API 36.
Source was copied from `../iDrugConnections-git-clean`; the original is unchanged.
Use this folder for all Play changes. No symlinks or shared mutable source directories.

## Distribution decisions

- Initial Play production distribution: Russia only (configure in Play Console).
- Existing application ID and production signing identity are retained. The Play app
  replaces, rather than installs alongside, the existing client. Do not enable a new
  unrelated Play signing key if installed-client upgrade continuity is required.
- No OTA implementation, installer permission, APK provider path or self-update UI.
  Updates of application code/native libraries go through Google Play only.
- Subscription/configuration refresh remains; it downloads data, not executable code.
- External purchase UI is allowed only after fresh Google Play country RU + explicit
  short-lived server authorization. Billing Library is used ONLY to query Play country,
  not to sell through Google. Non-RU/unknown/offline/unsupported Play accounts see
  a consumption-only client. No locale, IP, SIM, manual region override or review bypass.
- The payment backend is deployed on Prague but deliberately fail-closed pending Play
  Console/Integrity setup and real RU/non-RU Play-track tests. The server flag is active;
  real checkout still requires installing this build from the Play track. Integrity is
  checked only on purchase attempts.
- RC 96 restores Telegram subscription binding behind the same fresh RU/Integrity
  authorization. The exact Prague blocker is a missing Google service-account credential
  for Integrity decoding. See [RC 96 changes and activation](release/play/RELEASE_96.md).
- Device unlink now forces subscription recovery once the slot is free. Subscription
  descriptions are restored as expandable text. Fresh Traffic Rules enable IPv6 only.
- Owner contact: **iDrug LLC / idrugllc@gmail.com**. Settings opens the public
  https://idrug.pw/account-deletion request page. This is not automatic account deletion;
  actual full fulfillment/retention and the Android privacy policy still need approval/testing.
- VPN disclosure is mandatory for UI, tile and service starts. Unencrypted/unchecked
  TLS endpoints are rejected; plain VLESS/SOCKS and unaudited Naive imports cannot connect.
- Existing auto-refresh interval, low-battery deferral, tunnel optimizations and tile
  lifecycle logic are preserved. Optional push requires a separate opt-in.

## Build and verify

Use Linux/WSL, JDK 17+, Android SDK 37/build-tools 37, NDK 28.2.13676358 and the checked-in wrapper.
The pinned Xray build fetches dependencies on the first build.

```sh
bash scripts/verify-play-release.sh
```

Signing comes only from external environment: `IDRUG_KEYSTORE`,
`IDRUG_KEYSTORE_PASSWORD`, `IDRUG_KEY_ALIAS`, `IDRUG_KEY_PASSWORD`.
Never commit keys, passwords, account tokens, production profiles or release credentials.
Keep the R8 mapping and native symbols with each candidate. APK is for QA; AAB is for Play.

## Release status

This is a **release candidate, not authorization to publish**.
Complete [the release gates](release/play/RELEASE_CHECKLIST.md), especially server payments,
public Android privacy/deletion pages, signing enrollment, device tests and review access.
The old general README and historical audit documents describe the original channel;
this file and `release/play/` take precedence for Google Play.

Prague backend workspace and rollout report:
`/home/bykk/projects/idrug-play-server-20260913-1554f9/PLAY_RELEASE_STATUS.md`.
