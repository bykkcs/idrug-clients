#!/usr/bin/env bash
set -euo pipefail
project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
build_dir="$project_dir/ui/build/awg-boottime"
commit=5c16489e2cd9ed3a0a7a27c7445bba5238132f86
original="$project_dir/ui/libs/amneziawg-tunnel-3.1.20260814.aar"
mkdir -p "$build_dir"
exec 9>"$build_dir/build.lock"
flock 9
printf '%s  %s\n' efd854265ecac295eefa7a01bdfa13f63a49f20caaa6ad61184211ad63551cb7 "$original" | sha256sum --check --status
if [[ ! -f "$build_dir/upstream.tar.gz" ]]; then
    curl --fail --location --retry 3 "https://codeload.github.com/amnezia-vpn/amneziawg-android/tar.gz/$commit" -o "$build_dir/upstream.tar.gz.part"
    mv "$build_dir/upstream.tar.gz.part" "$build_dir/upstream.tar.gz"
fi
printf '%s  %s\n' 5194f819a28822bb27bf4efdb4a67acfa4d87618ed0a9ac67b30dbced91e959e "$build_dir/upstream.tar.gz" | sha256sum --check --status
tar -xzf "$build_dir/upstream.tar.gz" -C "$build_dir"
source_dir="$build_dir/amneziawg-android-$commit/tunnel/tools/libwg-go"
patch --batch --forward -p1 -d "$source_dir" < "$project_dir/scripts/awg-patches/android.patch"
cp "$project_dir/scripts/awg-patches/"*.go "$project_dir/scripts/awg-patches/"*.c "$source_dir/"
export GOROOT
GOROOT=$(bash "$project_dir/scripts/prepare-android-go.sh" go1.25.0)
# Prevent go.mod or gomobile from silently replacing the patched runtime.
export GOTOOLCHAIN=local PATH="$GOROOT/bin:$PATH"
module_cache=$(go env GOMODCACHE)
mkdir -p "$build_dir/awg-core"
(cd "$source_dir" && go mod download github.com/amnezia-vpn/amneziawg-go/v3)
cp -a "$module_cache/github.com/amnezia-vpn/amneziawg-go/v3@v3.1.20260814/." "$build_dir/awg-core/"
chmod -R u+w "$build_dir/awg-core"
patch --batch --forward -p1 -d "$build_dir/awg-core" < "$project_dir/scripts/awg-patches/boundif.patch"
(cd "$source_dir" && go mod edit -replace "github.com/amnezia-vpn/amneziawg-go/v3=$build_dir/awg-core")
export ANDROID_HOME=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$(sed -n 's/^sdk.dir=//p' "$project_dir/local.properties")}}
export ANDROID_NDK_HOME=${ANDROID_NDK_HOME:-$ANDROID_HOME/ndk/28.2.13676358}
export CC="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android24-clang"
export CGO_CFLAGS="--sysroot=$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/sysroot"
mkdir -p "$build_dir/aar/jni/arm64-v8a"
(
    cd "$build_dir/amneziawg-android-$commit/tunnel/tools/libwg-go"
    GOOS=android GOARCH=arm64 CGO_ENABLED=1 go build -p 2 -tags linux -trimpath -buildvcs=false \
        -ldflags='-buildid= -extldflags=-Wl,-z,max-page-size=16384,-z,common-page-size=16384,-z,relro,-z,now' \
        -buildmode=c-shared -o "$build_dir/aar/jni/arm64-v8a/libwg-go.so" .
)
go run "$project_dir/scripts/go-runtime/verify-boottime.go" "$build_dir/aar/jni/arm64-v8a/libwg-go.so"
# Preserve the original Java ABI, manifest and helper libraries; replace only AWG Go.
cp "$original" "$build_dir/amneziawg-boottime-next.aar"
(cd "$build_dir/aar" && zip -q "$build_dir/amneziawg-boottime-next.aar" jni/arm64-v8a/libwg-go.so)
go run "$project_dir/scripts/go-runtime/verify-boottime.go" "$build_dir/amneziawg-boottime-next.aar"
mv "$build_dir/amneziawg-boottime-next.aar" "$build_dir/amneziawg-boottime.aar"
