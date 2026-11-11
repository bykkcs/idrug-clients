#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export JAVA_HOME=${JAVA_HOME:-/usr/lib/jvm/java-21-openjdk-amd64}
export PATH="$JAVA_HOME/bin:$PATH"
sdk=${ANDROID_HOME:-/home/bykk/android-sdk}
base=iDrugConnections-Play-2.0.82-alpha.4-101
dest="/mnt/c/Users/bykk/Downloads/$base"
aab=ui/build/outputs/bundle/googleplay/ui-googleplay.aab
apk=ui/build/outputs/apk/googleplay/ui-googleplay.apk
metadata=$("$sdk/build-tools/37.0.0/aapt2" dump badging "$apk")
[[ "$metadata" == *"versionCode='101' versionName='2.0.82-alpha.4'"* ]]
java scripts/VerifyBundleSignature.java "$aab"
"$sdk/build-tools/37.0.0/apksigner" verify "$apk"
test ! -e "$dest"
test ! -e "$dest.aab"
mkdir -p "$dest/reports"
cp "$aab" "$dest.aab"
cp "$apk" "$dest/$base.apk"
cp ui/build/outputs/mapping/googleplay/mapping.txt "$dest/mapping-101.txt"
cp ui/build/outputs/native-debug-symbols/googleplay/native-debug-symbols.zip "$dest/native-debug-symbols-101.zip"
cp release/play/RELEASE_101.md release/play/RELEASE_NOTES_101.txt "$dest/"
cp /tmp/idrug-play101-build.log "$dest/reports/build.log"
cp ui/build/reports/lint-results-googleplay.txt "$dest/reports/"
cp -a ui/build/test-results/testGoogleplayUnitTest "$dest/reports/unit-tests"
cp /tmp/idrug-play101-native-tests.log "$dest/reports/native-tests.log"
cp /tmp/idrug-play101-native-build-info.txt "$dest/reports/native-build-info.txt"
cp /tmp/idrug-play101-config-validation.log "$dest/reports/config-validation.log"
tar --exclude='.git' --exclude='*.orig' --exclude='*.rej' -czf "$dest/native-sources-2.0.82-alpha.4-101.tar.gz" \
    THIRD_PARTY_NOTICES.md scripts/build-patched-xray.sh scripts/xray-patches \
    scripts/build-play-graphics.sh ui/build/play-graphics/source ui/src/main/jni \
    ui/build/patched-xray-26.9.9/libxray ui/build/patched-xray-26.9.9/xray-core
sha256sum "$dest.aab" "$dest/$base.apk"
