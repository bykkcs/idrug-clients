#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export JAVA_HOME=${JAVA_HOME:-/usr/lib/jvm/java-21-openjdk-amd64}
export PATH="$JAVA_HOME/bin:$PATH"
sdk=${ANDROID_HOME:-/home/bykk/android-sdk}
base=iDrugConnections-Play-2.0.83-alpha.5-102
dest="/mnt/c/Users/bykk/Downloads/$base"
aab=ui/build/outputs/bundle/googleplay/ui-googleplay.aab
apk=ui/build/outputs/apk/googleplay/ui-googleplay.apk
metadata=$("$sdk/build-tools/37.0.0/aapt2" dump badging "$apk")
[[ "$metadata" == *"versionCode='102' versionName='2.0.83-alpha.5'"* ]]
java scripts/VerifyBundleSignature.java "$aab"
"$sdk/build-tools/37.0.0/apksigner" verify "$apk"
test ! -e "$dest"
test ! -e "$dest.aab"
mkdir -p "$dest/reports"
cp "$aab" "$dest.aab"
cp "$apk" "$dest/$base.apk"
cp ui/build/outputs/mapping/googleplay/mapping.txt "$dest/mapping-102.txt"
cp ui/build/outputs/native-debug-symbols/googleplay/native-debug-symbols.zip "$dest/native-debug-symbols-102.zip"
cp release/play/RELEASE_102.md release/play/RELEASE_NOTES_102.txt "$dest/"
cp /tmp/idrug-play102-build.log "$dest/reports/build.log"
cp ui/build/reports/lint-results-googleplay.txt "$dest/reports/"
cp -a ui/build/test-results/testGoogleplayUnitTest "$dest/reports/unit-tests"
cp /tmp/idrug-play102-native-tests.log "$dest/reports/native-tests.log"
cp /tmp/idrug-play102-native-regression.log "$dest/reports/native-regression.log"
cp /tmp/idrug-play102-native-build-info.txt "$dest/reports/native-build-info.txt"
cp /tmp/idrug-play102-bundle-validation.log "$dest/reports/bundle-validation.log"
cp /tmp/idrug-play102-bundle-manifest.xml "$dest/reports/bundle-manifest.xml"
tar --exclude='.git' --exclude='*.orig' --exclude='*.rej' -czf "$dest/native-sources-2.0.83-alpha.5-102.tar.gz" \
    THIRD_PARTY_NOTICES.md scripts/build-patched-xray.sh scripts/xray-patches \
    scripts/build-play-graphics.sh ui/build/play-graphics/source ui/src/main/jni \
    ui/build/patched-xray-26.9.9/libxray ui/build/patched-xray-26.9.9/xray-core
cmp "$aab" "$dest.aab"
cmp "$apk" "$dest/$base.apk"
sha256sum "$dest.aab" "$dest/$base.apk"
