#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export JAVA_HOME=${JAVA_HOME:-/usr/lib/jvm/java-21-openjdk-amd64}
export PATH="$JAVA_HOME/bin:$PATH"
sdk=${ANDROID_HOME:-/home/bykk/android-sdk}
dest=/mnt/c/Users/bykk/Downloads/iDrugConnections-Play-2.0.79-alpha.1-98
aab=ui/build/outputs/bundle/googleplay/ui-googleplay.aab
apk=ui/build/outputs/apk/googleplay/ui-googleplay.apk
metadata=$("$sdk/build-tools/37.0.0/aapt2" dump badging "$apk")
[[ "$metadata" == *"versionCode='98' versionName='2.0.79-alpha.1'"* ]]
java scripts/VerifyBundleSignature.java "$aab"
"$sdk/build-tools/37.0.0/apksigner" verify --print-certs "$apk"
test ! -e "$dest"
mkdir -p "$dest/reports"
cp "$aab" "$dest/iDrugConnections-Play-2.0.79-alpha.1-98.aab"
cp "$apk" "$dest/iDrugConnections-Play-2.0.79-alpha.1-98.apk"
cp ui/build/outputs/mapping/googleplay/mapping.txt "$dest/mapping-98.txt"
cp ui/build/outputs/native-debug-symbols/googleplay/native-debug-symbols.zip "$dest/native-debug-symbols-98.zip"
cp release/play/RELEASE_98_ALPHA.md release/play/RELEASE_NOTES_98.txt "$dest/"
cp /tmp/idrug-play98-build.log "$dest/reports/build.log"
cp ui/build/reports/lint-results-googleplay.txt "$dest/reports/"
cp -a ui/build/test-results/testGoogleplayUnitTest "$dest/reports/unit-tests"
cd "$dest"
sha256sum ./*.aab ./*.apk mapping-98.txt native-debug-symbols-98.zip > SHA256SUMS
sha256sum -c SHA256SUMS
