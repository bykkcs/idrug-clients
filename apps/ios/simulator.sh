#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ $(uname -s) == Darwin && $(uname -m) == arm64 ]] || { echo "Requires macOS on Apple Silicon"; exit 1; }
xcrun --sdk iphonesimulator --show-sdk-version
IOS_SIMULATOR_ONLY=1 IOS_DEVICE_ONLY=0 bash Core/build.sh
gzip -dc ../android/ui/src/main/resources/idrug/incy-routing.json.gz > App/Routing.json
xcodegen generate
args=(-project iDrug.xcodeproj -scheme iDrug -derivedDataPath build/Simulator)
xcodebuild -resolvePackageDependencies "${args[@]}"
xcodebuild -quiet "${args[@]}" -disableAutomaticPackageResolution -configuration Release \
  -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CODE_SIGN_IDENTITY=- CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=NO build
app=build/Simulator/Build/Products/Release-iphonesimulator/iDrug.app
for bin in "$app/iDrug" "$app/PlugIns/PacketTunnel.appex/PacketTunnel" "$app/PlugIns/LiveVPN.appex/LiveVPN";do
  lipo "$bin" -verify_arch arm64
  xcrun vtool -show-build "$bin" | grep -Eq 'platform[[:space:]]+IOSSIMULATOR[[:space:]]*$'
done
test -s "$app/Routing.json"
mkdir -p dist
archive=dist/iDrug-Simulator-arm64.zip
ditto -c -k --norsrc --keepParent "$app" "$archive"
unzip -tq "$archive"
verify=$(mktemp -d)
trap 'rm -rf "$verify"' EXIT
ditto -x -k "$archive" "$verify"
test -x "$verify/iDrug.app/iDrug"
phone=$(xcrun simctl list devices available -j | python3 -c 'import json,sys; print(next(d["udid"] for k,ds in sorted(json.load(sys.stdin)["devices"].items(),reverse=True) if "iOS" in k for d in ds if d["name"].startswith("iPhone")))')
xcrun simctl bootstatus "$phone" -b
xcrun simctl install "$phone" "$verify/iDrug.app"
id=$(plutil -extract CFBundleIdentifier raw "$verify/iDrug.app/Info.plist")
xcrun simctl launch "$phone" "$id"
shasum -a 256 "$archive"
