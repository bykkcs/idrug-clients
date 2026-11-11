#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
sdk=${ANDROID_HOME:-/home/bykk/android-sdk}
apk=ui/build/outputs/apk/googleplay/ui-googleplay-unsigned.apk
if [[ ! -f "$apk" ]]; then apk=ui/build/outputs/apk/googleplay/ui-googleplay.apk; fi
dest=/mnt/c/Users/bykk/Downloads/iDRUG-120-hardening-test.apk
[[ ! -e "$dest" ]] || { echo 'Test artifact already exists; refusing to overwrite'; exit 1; }
metadata=$("$sdk/build-tools/37.0.0/aapt2" dump badging "$apk")
[[ "$metadata" == *"name='pw.idrug.connections'"* ]]
[[ "$metadata" == *"versionCode='120' versionName='2.0.85-alpha.23-hardening-test'"* ]]
# Deliberately the same LOCAL TEST certificate as candidate 119, not Play signing.
"$sdk/build-tools/37.0.0/apksigner" sign \
  --ks /home/bykk/.android/debug.keystore --ks-key-alias androiddebugkey \
  --ks-pass pass:android --key-pass pass:android --out "$dest" "$apk"
"$sdk/build-tools/37.0.0/apksigner" verify --verbose --print-certs "$dest"
"$sdk/build-tools/37.0.0/zipalign" -c -P 16 4 "$dest"
sha256sum "$dest"
