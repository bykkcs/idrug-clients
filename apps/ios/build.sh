set -euo pipefail
case "${1:-all}" in
  all)
    IOS_DEVICE_ONLY=1 bash Core/build.sh
    bash build.sh device
    # Device-only release. The simulator is not part of this pipeline.
    bash build.sh package
    ;;
  device)
    test -s App/Assets.xcassets/AppIcon.appiconset/AppIcon~ios-marketing.png
    gzip -dc ../android/ui/src/main/resources/idrug/incy-routing.json.gz > App/Routing.json
    xcodegen generate
    xcodebuild -resolvePackageDependencies -project iDrug.xcodeproj -scheme iDrug -derivedDataPath build/Derived
    xcodebuild -quiet -showBuildTimingSummary -disableAutomaticPackageResolution -project iDrug.xcodeproj -scheme iDrug -configuration Release -destination 'generic/platform=iOS' -derivedDataPath build/Derived CODE_SIGNING_ALLOWED=NO ARCHS=arm64 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) IDRUG_SIDELOAD' build
    ;;
  test)
    gzip -dc ../android/ui/src/main/resources/idrug/incy-routing.json.gz > App/Routing.json
    sim=$(xcrun simctl list devices available -j | python3 -c 'import json,sys; print(next(d["udid"] for k,ds in sorted(json.load(sys.stdin)["devices"].items(),reverse=True) if "iOS" in k for d in ds if d["name"].startswith("iPhone")))')
    rm -rf build/Checks.xcresult
    xcrun simctl bootstatus "$sim" -b
    xcodebuild -project iDrug.xcodeproj -scheme iDrug -destination "id=$sim" -parallel-testing-enabled NO -derivedDataPath build/Derived -resultBundlePath build/Checks.xcresult -test-timeouts-enabled YES -default-test-execution-time-allowance 90 -maximum-test-execution-time-allowance 180 test
    ;;
  package)
    rm -rf build/Payload dist
    mkdir -p build/Payload dist
    ditto build/Derived/Build/Products/Release-iphoneos/iDrug.app build/Payload/iDrug.app
    app=build/Payload/iDrug.app
    test -s "$app/Routing.json"
    ext=$app/PlugIns/PacketTunnel.appex
    live=$app/PlugIns/LiveVPN.appex
    # Strip unlinked static XCFramework stub bundles (Firebase SPM ships MinimumOSVersion=100.0 stubs that break IPA install).
    if [ -d "$app/Frameworks" ]; then
      if ! otool -L "$app/iDrug" "$ext/PacketTunnel" "$live/LiveVPN" | grep -q '@rpath/'; then
        rm -rf "$app/Frameworks"
      fi
    fi
    test ! -d "$app/Frameworks"
    test "$(plutil -extract NSExtension.NSExtensionPointIdentifier raw "$live/Info.plist")" = com.apple.widgetkit-extension
    test "$(plutil -extract NSSupportsLiveActivities raw "$app/Info.plist")" = true
    for binary in "$live/LiveVPN" "$app/iDrug" "$ext/PacketTunnel"; do
      lipo "$binary" -verify_arch arm64
      xcrun vtool -show-build "$binary" | grep -E 'platform IOS$'
    done
    for plist in "$app/Info.plist" "$ext/Info.plist"; do
      test "$(plutil -extract MinimumOSVersion raw "$plist")" = "16.0"
    done
    test "$(plutil -extract CFBundleURLTypes.0.CFBundleURLSchemes.0 raw "$app/Info.plist")" = idrug
    test "$(plutil -extract NSExtension.NSExtensionPointIdentifier raw "$ext/Info.plist")" = com.apple.networkextension.packet-tunnel
    test "$(plutil -extract CFBundleIdentifier raw "$ext/Info.plist")" = "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist").PacketTunnel"
    config="$app/GoogleService-Info.plist"
    plutil -lint "$config"
    test "$(plutil -extract BUNDLE_ID raw "$config")" = "$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")"
    test "$(plutil -extract REVERSED_CLIENT_ID raw "$config")" = "$(plutil -extract CFBundleURLTypes.1.CFBundleURLSchemes.0 raw "$app/Info.plist")"
    test "$(plutil -extract CLIENT_ID raw "$config")" != ""
    version=$(plutil -extract CFBundleShortVersionString raw "$app/Info.plist")
    build_number=$(plutil -extract CFBundleVersion raw "$app/Info.plist")
    ipa="iDrug-Connections-iOS-$version-$build_number-arm64-unsigned.ipa"
    (cd build && zip -qry "../dist/$ipa" Payload)
    cp build/module.json Tunnel.entitlements dist/
    (cd dist && unzip -tq "$ipa" && shasum -a 256 "$ipa" | tee SHA256SUMS)
    ;;
  *) exit 2 ;;
esac
