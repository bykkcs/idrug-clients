#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
patch_dir="$project_dir/scripts/xray-patches"
build_dir="$project_dir/ui/build/patched-xray-26.10.21"
wrapper_commit=50b95979f5db551bd273165cf469e5daaf791341
core_version=v1.260327.1-0.20261021115930-1b1647cd9ddf
export GOROOT
GOROOT=$(bash "$project_dir/scripts/prepare-android-go.sh" go1.27.3)
export GOTOOLCHAIN=local PATH="$GOROOT/bin:$PATH"
mode=${1:-android}
mkdir -p "$build_dir"
exec 9>"$build_dir/build.lock"
flock 9

# Work only in disposable build output; source inputs and the original AAR stay
# untouched. Downloads use immutable commits and Go's checked module sums.
if [[ ! -f "$build_dir/libxray-$wrapper_commit.tar.gz" ]]; then
    curl --fail --location --retry 3 \
        "https://api.github.com/repos/XTLS/libXray/tarball/$wrapper_commit" \
        -o "$build_dir/libxray-$wrapper_commit.tar.gz.part"
    mv "$build_dir/libxray-$wrapper_commit.tar.gz.part" "$build_dir/libxray-$wrapper_commit.tar.gz"
fi
printf '%s  %s\n' d727bff7cc4282b7c78cc8b35885bd1a974843717bddfe587e44d8b0fd6ef8c3 "$build_dir/libxray-$wrapper_commit.tar.gz" | sha256sum --check --status
mkdir -p "$build_dir/libxray" "$build_dir/xray-core"
tar -xzf "$build_dir/libxray-$wrapper_commit.tar.gz" -C "$build_dir/libxray" --strip-components=1
cd "$build_dir/libxray"
go mod edit -require "github.com/xtls/xray-core@$core_version"
go mod download github.com/xtls/xray-core
module_cache=$(go env GOMODCACHE)
cp -a "$module_cache/github.com/xtls/xray-core@$core_version/." "$build_dir/xray-core/"
chmod -R u+w "$build_dir/xray-core"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/core.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/activity-timer-lifetime.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/udp-listener-exclusive.patch"
cp "$patch_dir/udp_listener_exclusive_linux_test.go" "$build_dir/xray-core/transport/internet/idrug_udp_listener_linux_test.go"
cp "$patch_dir/activity_timer_test.go" "$build_dir/xray-core/common/signal/idrug_timer_race_test.go"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/transports.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/xhttp-drain.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/xhttp-reader-lifetime.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/dns.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/dns-tcp-cancellation.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/dns-owner-lifetime.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/dns-quic-lifetime.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/dns-cache-publication.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/dns-waiter-cancellation.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/platform-dns.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/hysteria-lifetime.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/grpc-drain.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/udp-dispatcher-lifetime.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/udp-dial-cancellation.patch"
cp "$patch_dir/udp_dial_context.go" "$build_dir/xray-core/transport/internet/idrug_udp_context.go"
cp "$patch_dir/udp_dial_context_test.go" "$build_dir/xray-core/transport/internet/idrug_udp_cancellation_test.go"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/inbound_runtime.patch"
mkdir -p "$build_dir/xray-core/common/idrugpath"
cp "$project_dir/scripts/native-path/"*.go "$build_dir/xray-core/common/idrugpath/"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/observatory_network.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/burst-network-lifetime.patch"
patch --batch --forward -d "$build_dir/xray-core" -p1 < "$patch_dir/burst-config-bounds.patch"
cp "$patch_dir/burst_config_test.go" "$build_dir/xray-core/infra/conf/idrug_burst_config_test.go"
cp "$patch_dir/burst_runtime_test.go" "$build_dir/xray-core/app/observatory/burst/idrug_runtime_test.go"
cp "$patch_dir/observer_runtime_test.go" "$build_dir/xray-core/app/observatory/idrug_runtime_test.go"
cp "$patch_dir/observer_wrapper.go" idrug_observer.go
cp "$patch_dir/idle_wrapper.go" idrug_idle.go
cp "$patch_dir/runtime_tuning.go" idrug_runtime_tuning.go
cp "$patch_dir/runtime_tuning_android.go" idrug_runtime_tuning_android.go
cp "$patch_dir/runtime_tuning_test.go" idrug_runtime_tuning_test.go
cp "$patch_dir/udp_dispatcher_runtime_test.go" "$build_dir/xray-core/transport/internet/udp/idrug_runtime_test.go"
cp "$patch_dir/inbound_runtime.go" "$build_dir/xray-core/app/proxyman/inbound/idrug_runtime.go"
cp "$patch_dir/inbound_runtime_test.go" "$build_dir/xray-core/app/proxyman/inbound/idrug_runtime_test.go"
patch --batch --forward -p1 < "$patch_dir/wrapper.patch"
patch --batch --forward -p1 < "$patch_dir/wrapper-platform-dns.patch"
cp "$patch_dir/persistent.go" "$build_dir/xray-core/app/dns/fakedns/idrug_persistent.go"
cp "$patch_dir/persistent_wrapper.go" idrug_persistent.go
cp "$patch_dir/network_wrapper.go" idrug_network.go
cp "$patch_dir/awg_probe.go" idrug_awg_probe.go
cp "$patch_dir/awg_probe_test.go" idrug_awg_probe_test.go
cp "$patch_dir/traffic_probe_wrapper.go" idrug_traffic_probe.go
cp "$patch_dir/traffic_probe.go" xray/idrug_traffic_probe.go
cp "$patch_dir/traffic_probe_test.go" xray/idrug_traffic_probe_test.go
rm -f dns/idrug_network_android.go
cp "$patch_dir/network_dns_android.go" dns/idrug_network_install.go
cp "$patch_dir/network_resolver_install_test.go" dns/idrug_network_install_test.go
cp "$patch_dir/network_resolver.go" dns/idrug_network_resolver.go
cp "$patch_dir/network_resolver_test.go" dns/idrug_network_resolver_test.go
cp "$patch_dir/dns_runtime.go" "$build_dir/xray-core/app/dns/idrug_runtime.go"
cp "$patch_dir/dns_owner_lifetime.go" "$build_dir/xray-core/app/dns/idrug_owner_lifetime.go"
cp "$patch_dir/dns_runtime_test.go" "$build_dir/xray-core/app/dns/idrug_runtime_test.go"
cp "$patch_dir/dns_singleflight_test.go" "$build_dir/xray-core/app/dns/idrug_singleflight_test.go"
cp "$patch_dir/dns_quic_runtime_test.go" "$build_dir/xray-core/app/dns/idrug_quic_runtime_test.go"
cp "$patch_dir/dns_tcp_runtime_test.go" "$build_dir/xray-core/app/dns/idrug_tcp_runtime_test.go"
cp "$patch_dir/runtime_transports.go" xray/idrug_runtime_transports.go
cp "$patch_dir/hysteria_runtime.go" "$build_dir/xray-core/transport/internet/hysteria/idrug_runtime.go"
cp "$patch_dir/hysteria_runtime_test.go" "$build_dir/xray-core/transport/internet/hysteria/idrug_runtime_test.go"
cp "$patch_dir/grpc_runtime.go" "$build_dir/xray-core/transport/internet/grpc/idrug_runtime.go"
cp "$patch_dir/xhttp_runtime.go" "$build_dir/xray-core/transport/internet/splithttp/idrug_runtime.go"
cp "$patch_dir/grpc_runtime_test.go" "$build_dir/xray-core/transport/internet/grpc/idrug_runtime_test.go"
cp "$patch_dir/xhttp_runtime_test.go" "$build_dir/xray-core/transport/internet/splithttp/idrug_runtime_test.go"
cp "$patch_dir/runtime_test.go" xray/idrug_runtime_test.go
cp "$patch_dir/recovery_soak_test.go" xray/idrug_recovery_soak_test.go
cp "$patch_dir/routing_dns_test.go" xray/idrug_routing_dns_test.go
cp "$patch_dir/dialer_test.go" "$build_dir/xray-core/transport/internet/idrug_dialer_test.go"
cp "$patch_dir/splithttp_soak_test.go" "$build_dir/xray-core/transport/internet/splithttp/idrug_soak_test.go"
cp "$patch_dir/grpc_soak_test.go" "$build_dir/xray-core/transport/internet/grpc/idrug_soak_test.go"
cp "$patch_dir/hysteria_soak_test.go" "$build_dir/xray-core/transport/internet/hysteria/idrug_soak_test.go"
cp "$patch_dir/dns_soak_test.go" "$build_dir/xray-core/app/dns/idrug_soak_test.go"
go mod edit -replace "github.com/xtls/xray-core=$build_dir/xray-core"
go mod edit -require=github.com/amnezia-vpn/amneziawg-go/v3@v3.1.20260814
go mod tidy

case "$mode" in
    test)
        go test -race . -run '^TestIDrugAWG'
        go test -race ./xray ./controller ./dns
        (cd "$build_dir/xray-core" && go test -race ./common/signal ./common/idrugpath ./app/observatory ./app/observatory/burst; go test -race ./infra/conf -run TestIDrugBurst; go test -race ./app/dns -run '^TestIDrug')
        (cd "$build_dir/xray-core" && go test -race ./app/proxyman/inbound ./transport/internet/udp -run '^TestIDrug')
        (cd "$build_dir/xray-core" && go test -race ./app/dns/fakedns ./transport/internet -run 'TestIDrug|TestFakeDNS')
        # Upstream TLS/QUIC server tests race their OCSP certificate refresh and
        # a test-local flag; it is outside this Android client integration.
        (cd "$build_dir/xray-core" && go test -race ./transport/internet/grpc ./transport/internet/splithttp ./transport/internet/hysteria -run '^TestIDrug')
        (cd "$build_dir/xray-core" && go test ./transport/internet/grpc ./transport/internet/splithttp)
        ;;
    validate)
        shift
        for config_path in "$@"; do
            go run -ldflags=-checklinkname=0 github.com/xtls/xray-core/main run -test -c "$config_path"
        done
        ;;
    android)
        export ANDROID_HOME=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$(sed -n 's/^sdk.dir=//p' "$project_dir/local.properties")}}
        export ANDROID_NDK_HOME=${ANDROID_NDK_HOME:-$ANDROID_HOME/ndk/28.2.13676358}
        mkdir -p "$build_dir/bin"
        go build -o "$build_dir/bin/gobind" golang.org/x/mobile/cmd/gobind
        export PATH="$build_dir/bin:$PATH"
        go run golang.org/x/mobile/cmd/gomobile bind -target=android/arm64 -androidapi=24 \
            -ldflags='-checklinkname=0 -extldflags=-Wl,-z,max-page-size=16384,-z,common-page-size=16384' \
            -o "$build_dir/libXray-26.10.21-patched-next.aar" .
        go run "$project_dir/scripts/go-runtime/verify-boottime.go" "$build_dir/libXray-26.10.21-patched-next.aar"
        mv "$build_dir/libXray-26.10.21-patched-next.aar" "$build_dir/libXray-26.10.21-patched.aar"
        ;;
    *) printf 'Usage: %s [android|test|validate CONFIG...]\n' "$0" >&2; exit 2 ;;
esac
