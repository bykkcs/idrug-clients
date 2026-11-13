#!/usr/bin/env bash
set -euo pipefail
project_dir=$(cd "$(dirname "$0")/.." && pwd)
cd "$project_dir"
: "${IDRUG_KEYSTORE:?Set the existing production keystore path outside source control}"
: "${IDRUG_KEYSTORE_PASSWORD:?Set the keystore password outside source control}"
: "${IDRUG_KEY_ALIAS:?Set the signing alias outside source control}"
: "${IDRUG_KEY_PASSWORD:?Set the key password outside source control}"

# Keep full lint separate from lintVital; parallel IDE/UAST analysis can crash the tool.
./gradlew --no-parallel --max-workers=2 --console=plain \
    -I scripts/release-unit-tests.init.gradle \
    :ui:testGoogleplayUnitTest :ui:bundleGoogleplay :ui:assembleGoogleplay
./gradlew --no-parallel --max-workers=1 --console=plain :ui:lintGoogleplay
python3 scripts/check-play-artifact.py ui/build/outputs/bundle/googleplay/ui-googleplay.aab
python3 scripts/check-play-artifact.py ui/build/outputs/apk/googleplay/ui-googleplay.apk
java scripts/VerifyBundleSignature.java ui/build/outputs/bundle/googleplay/ui-googleplay.aab
sdk_dir=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$(sed -n 's/^sdk.dir=//p' local.properties)}}
"$sdk_dir/build-tools/37.0.0/apksigner" verify --verbose --print-certs ui/build/outputs/apk/googleplay/ui-googleplay.apk
"$sdk_dir/build-tools/37.0.0/zipalign" -c -P 16 4 ui/build/outputs/apk/googleplay/ui-googleplay.apk
printf 'Local artifact checks passed. Server, policy, Play Console and real-device release gates still apply.\n'
