#!/usr/bin/env bash
# Run from a checkout containing the agent, UI sources and android/.
# Existing APK signing identities are intentionally kept outside the checkout.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${ANDROID_HOME:?Expected Android SDK}"
: "${ANDROID_NDK_HOME:?Expected Android NDK}"
: "${APK_BIN:?Expected OpenWrt apk wrapper from ImageBuilder}"
: "${GRADLE:=gradle}"
# Do not promote production assets/pin from a lab build.
[[ "${IDRUG_IMAGE_BENCH:-0}" == 0 ]] || { echo "Bench build: use build-bridge.sh and Gradle app-only, not build-release.sh" >&2; exit 1; }
export GOTOOLCHAIN=go1.27.5
test -s "$HOME/.local/state/idrug-home/mobile/release.p12"
test -s "$HOME/.local/state/idrug-home/mobile/release.pass"
scripts/build.sh
target=android/app/src/main/assets
mkdir -p "$target" build/phone
packaging/build-ipk.sh build/idrug-home-arm64 - build/phone
packaging/build-apk.sh build/idrug-home-arm64 - build/phone
args=()
if [[ -n "${FIRMWARE:-}" ]]; then args+=(--firmware "$FIRMWARE"); fi
# Do not replace an immutable directory just because someone ran a build.
python3 scripts/release-api.py "${args[@]}"
# The checked-in pin is the last verified build. Only promote a new pin
# after Gradle, signing and all independent artifact checks succeed.
candidate=$(mktemp -d "$PWD/build/release-assets.XXXXXXXX")
trap 'rm -rf -- "$candidate"' EXIT
cp -R "$target/." "$candidate/"
cp build/public/api/v1/home/releases/0.18.0/manifest.sha256 "$candidate/release.pin"
export IDRUG_RELEASE_ASSETS="$candidate"
android/build-bridge.sh
(cd android && "$GRADLE" :app:assembleRelease :app:testDebugUnitTest)
android/verify-release.sh
# build/ and the tracked assets are in this checkout; rename atomically.
mv -f -- "$candidate/release.pin" "$target/release.pin"
