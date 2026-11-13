#!/usr/bin/env bash
set -euo pipefail
project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
build_dir="$project_dir/ui/build/mihomo"
commit=88dcbf7f1614a67c3b36b848ee3592dfa92ada36
export GOROOT
GOROOT=$(bash "$project_dir/scripts/prepare-android-go.sh" go1.27.3)
export GOTOOLCHAIN=local PATH="$GOROOT/bin:$PATH"
mkdir -p "$build_dir/module"
exec 9>"$build_dir/build.lock"
flock 9
if [[ ! -f "$build_dir/upstream.tar.gz" ]]; then
    curl --fail --location --retry 3 "https://codeload.github.com/MetaCubeX/mihomo/tar.gz/$commit" -o "$build_dir/upstream.tar.gz.part"
    mv "$build_dir/upstream.tar.gz.part" "$build_dir/upstream.tar.gz"
fi
printf '%s  %s\n' 77643ec763a92b330a0b4a44870f78ee05c08792897e7f5e40a3654415c5f077 "$build_dir/upstream.tar.gz" | sha256sum --check --status
tar -xzf "$build_dir/upstream.tar.gz" -C "$build_dir"
patch --batch --forward -d "$build_dir/mihomo-$commit" -p1 < "$project_dir/scripts/mihomo-patches/log-race.patch"
patch --batch --forward -d "$build_dir/mihomo-$commit" -p1 < "$project_dir/scripts/mihomo-patches/auth-race.patch"
mkdir -p "$build_dir/mihomo-$commit/common/idrugpath"
cp "$project_dir/scripts/native-path/"*.go "$build_dir/mihomo-$commit/common/idrugpath/"
patch --batch --forward -d "$build_dir/mihomo-$commit" -p1 < "$project_dir/scripts/mihomo-patches/physical-network.patch"
patch --batch --forward -d "$build_dir/mihomo-$commit" -p1 < "$project_dir/scripts/mihomo-patches/dns-network-epoch.patch"
cp "$project_dir/scripts/mihomo-patches/dns_epoch_test.go" "$build_dir/mihomo-$commit/dns/idrug_epoch_test.go"
cp "$project_dir/scripts/mihomo-patches/provider_health_test.go" "$build_dir/mihomo-$commit/adapter/provider/idrug_health_test.go"
patch --batch --forward -d "$build_dir/mihomo-$commit" -p1 < "$project_dir/scripts/mihomo-patches/fakeip-continuity.patch"
patch --batch --forward -d "$build_dir/mihomo-$commit" -p1 < "$project_dir/scripts/mihomo-patches/route-only-destination.patch"
patch --batch --forward -d "$build_dir/mihomo-$commit" -p1 < "$project_dir/scripts/mihomo-patches/network-lifetime.patch"
cp "$project_dir/scripts/mihomo-patches/network_lifetime.go" "$build_dir/mihomo-$commit/component/dialer/idrug_network_lifetime.go"
utls_dir="$build_dir/utls-patched"
go mod download github.com/metacubex/utls@v1.8.8
utls_source="$(go env GOMODCACHE)/github.com/metacubex/utls@v1.8.8"
mkdir -p "$utls_dir"
chmod -R u+w "$utls_dir"
cp -R "$utls_source/." "$utls_dir/"
chmod u+w "$utls_dir/u_common.go" "$utls_dir/u_parrots.go"
patch --batch --forward -d "$utls_dir" -p1 < "$project_dir/scripts/mihomo-patches/utls-modern-browsers.patch"
patch --batch --forward -d "$build_dir/mihomo-$commit" -p1 < "$project_dir/scripts/mihomo-patches/fingerprints.patch"
cp "$project_dir/scripts/mihomo-native/go.mod" "$project_dir/scripts/mihomo-native/api.go" "$project_dir/scripts/mihomo-native/android.go" "$project_dir/scripts/mihomo-native/jni.c" "$build_dir/module/"
cp "$project_dir/scripts/mihomo-native/"*_test.go "$build_dir/module/"
cd "$build_dir/module"
go mod edit -replace "github.com/metacubex/mihomo=$build_dir/mihomo-$commit"
go mod edit -replace "github.com/metacubex/utls=$utls_dir"
go mod tidy
if [[ ${1:-android} == test ]]; then
    export CGO_CFLAGS="-I/usr/lib/jvm/java-21-openjdk-amd64/include -I/usr/lib/jvm/java-21-openjdk-amd64/include/linux"
    go test -p 2 -race -v .
    go test -race github.com/metacubex/mihomo/adapter/provider -run '^TestAndroidRecovery'
    go test -race github.com/metacubex/mihomo/dns -run '^TestIDrugDNS'
    (cd "$build_dir/mihomo-$commit" && go test -race ./common/idrugpath)
    exit
fi
export ANDROID_HOME=${ANDROID_HOME:-$(sed -n 's/^sdk.dir=//p' "$project_dir/local.properties")}
export ANDROID_NDK_HOME="$ANDROID_HOME/ndk/28.2.13676358"
mkdir -p "$build_dir/aar/jni/arm64-v8a" "$build_dir/empty"
export CC="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android24-clang"
export GOOS=android GOARCH=arm64 CGO_ENABLED=1
go build -p 2 -trimpath -buildmode=c-shared \
    -ldflags='-s -w -checklinkname=0 -extldflags=-Wl,-z,max-page-size=16384,-z,common-page-size=16384,-z,relro,-z,now' \
    -o "$build_dir/aar/jni/arm64-v8a/libidrugmihomo.so" .
cp "$project_dir/scripts/mihomo-native/AndroidManifest.xml" "$build_dir/aar/AndroidManifest.xml"
jar --create --file "$build_dir/aar/classes.jar" -C "$build_dir/empty" .
(cd "$build_dir/aar" && zip -q -r "$build_dir/idrug-mihomo-next.aar" AndroidManifest.xml classes.jar jni/arm64-v8a/libidrugmihomo.so)
GOOS="$(go env GOHOSTOS)" GOARCH="$(go env GOHOSTARCH)" CGO_ENABLED=0 \
    go run "$project_dir/scripts/go-runtime/verify-boottime.go" "$build_dir/idrug-mihomo-next.aar"
mv "$build_dir/idrug-mihomo-next.aar" "$build_dir/idrug-mihomo.aar"
