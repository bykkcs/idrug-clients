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
    xcodebuild -quiet -showBuildTimingSummary -disableAutomaticPackageResolution -project iDrug.xcodeproj -scheme iDrug -configuration Release -destination 'generic/platform=iOS' -derivedDataPath build/Derived CODE_SIGNING_ALLOWED=NO ARCHS=arm64 build
    ;;
  test)
    gzip -dc ../android/ui/src/main/resources/idrug/incy-routing.json.gz > App/Routing.json
    sim=$(xcrun simctl list devices available -j | python3 -c 'import json,sys; print(next(d["udid"] for k,ds in sorted(json.load(sys.stdin)["devices"].items(),reverse=True) if "iOS" in k for d in ds if d["name"].startswith("iPhone")))')
    rm -rf build/Checks.xcresult
    xcrun simctl bootstatus "$sim" -b
    xcodebuild -project iDrug.xcodeproj -scheme iDrug -destination "id=$sim" -parallel-testing-enabled NO -derivedDataPath build/Derived -resultBundlePath build/Checks.xcresult -test-timeouts-enabled YES -default-test-execution-time-allowance 90 -maximum-test-execution-time-allowance 180 test
    ;;
  package)
    # Stage away from dist; a failed check must not erase the last good IPA.
    mkdir -p dist
    stage=$(mktemp -d "$PWD/dist/.device-stage.XXXXXXXX")
    trap 'rm -rf -- "$stage"' EXIT
    mkdir "$stage/Payload" "$stage/out"
    ditto build/Derived/Build/Products/Release-iphoneos/iDrug.app "$stage/Payload/iDrug.app"
    app=$stage/Payload/iDrug.app
    test -s "$app/Routing.json"
    ext=$app/PlugIns/PacketTunnel.appex
    live=$app/PlugIns/LiveVPN.appex
    # Strip unlinked static XCFramework stub bundles (Firebase SPM ships MinimumOSVersion=100.0 stubs that break IPA install).
    if [ -d "$app/Frameworks" ]; then
      # Never treat a failed inspection (or grep -q SIGPIPE) as proof that
      # frameworks are unused. This target currently links statically.
      otool -L "$app/iDrug" "$ext/PacketTunnel" "$live/LiveVPN" > "$stage/linked.txt"
      if grep -F '@rpath/' "$stage/linked.txt" >/dev/null; then
        echo "Unexpected dynamically linked frameworks; refusing to strip or package" >&2
        exit 1
      fi
      rm -rf -- "$app/Frameworks"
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
    id=$(plutil -extract CFBundleIdentifier raw "$app/Info.plist")
    test "$id" = pw.idrug.connections
    test "$(plutil -extract CFBundleIdentifier raw "$live/Info.plist")" = "$id.LiveVPN"
    version=$(plutil -extract CFBundleShortVersionString raw "$app/Info.plist")
    build=$(plutil -extract CFBundleVersion raw "$app/Info.plist")
    [[ "$version" =~ ^[0-9]+([.][0-9]+){0,2}$ && "$build" =~ ^[0-9]+([.][0-9]+){0,2}$ ]]
    for plist in "$ext/Info.plist" "$live/Info.plist"; do
      test "$(plutil -extract CFBundleShortVersionString raw "$plist")" = "$version"
      test "$(plutil -extract CFBundleVersion raw "$plist")" = "$build"
    done
    ipa=iDrug-Connections-iOS-$version-arm64-unsigned.ipa
    (cd "$stage" && zip -qry "out/$ipa" Payload)
    cp build/module.json Tunnel.entitlements "$stage/out/"
    (cd "$stage/out" && unzip -tq "$ipa" && shasum -a 256 "$ipa" | tee SHA256SUMS)
    # All checks passed. Replace each output via a same-filesystem rename;
    # publish the matching checksum last. Unrelated dist files stay intact.
    for name in module.json Tunnel.entitlements "$ipa" SHA256SUMS; do
      mv -f "$stage/out/$name" "dist/$name"
    done
    ;;
  *) exit 2 ;;
esac
