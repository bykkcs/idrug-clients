#!/usr/bin/env bash
# Offline, Linux only. Everything runs in a private copy of pinned Xray.
set -euo pipefail
suite=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$suite/../../../apps/ios" && pwd)
export GOTOOLCHAIN=local GOPROXY=off GOWORK=off
go version
version=$(sed -n 's/^version=//p' "$root/Core/build.sh")
src="$(go env GOMODCACHE)/github.com/xtls/xray-core@$version"
test -f "$src/go.mod" || { echo "Missing cached Xray $version" >&2; exit 1; }
mkdir -p "$root/build"
tmp=$(mktemp -d "$root/build/throughput.XXXXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
cp -R "$src" "$tmp/xray"
chmod -R u+w "$tmp/xray"
cd "$tmp/xray"

# Use the production patch sequence. The bridge test also needs the mobile
# bindings and pinned, cached AWG module. Never run the Apple build steps.
python3 - "$root/Core/build.sh" > "$tmp/prepare.sh" <<'PY'
from pathlib import Path
import os
import sys
source = Path(sys.argv[1]).read_text()
start = source.index('patches="$root/../android/scripts/xray-patches"')
end = source.index('python3 "$root/Core/patch-retry.py"', start)
if os.getenv("JOURNAL") == "1":
    end = source.index("go get github.com/amnezia-vpn/amneziawg-go/", end)
print(source[start:source.index('\n', end)])
PY
export root
bash -eu -o pipefail "$tmp/prepare.sh" > "$tmp/patch.log" || { tail -20 "$tmp/patch.log"; exit 1; }
# Same Linux adaptation as ios-portable.yml. No physical TUN is created.
sed -i 's/^func NewTun(/func newLinuxTun(/' proxy/tun/tun_linux.go
if [[ ${RELEASE_CHECKS:-0} == 1 ]]; then
    # Keep the older end-to-end subscription/Geo fixtures and use exactly
    # the mobile patch sequence from the release (never build an Apple target).
    export IOS_SMART_OUTPUT="$root/build/PortableTests/smart"
    test -f "$IOS_SMART_OUTPUT/yandex-5.json" || { echo "Run the portable Swift suite first" >&2; exit 1; }
    export IOS_MIXED_FIXTURE="$root/../android/ui/src/test/resources/full-profile/mixed.json"
    export IOS_ROUTING_GZ="$root/../android/ui/src/main/resources/idrug/incy-routing.json.gz"
    mkdir -p mobilejson
    cp "$root/Core/"{mobilejson,mobilejson_compile,geotables,geotables_test}.go "$suite/smart/"*_test.go mobilejson/
    cp "$suite/../packet_test.go" proxy/tun/
    go test -timeout 120s -count=1 -v -run '^Test(GeoTables|IOSSmartDNSRoutes)$' ./mobilejson
    go test -timeout 120s -count=1 -v -run '^TestMobile' ./proxy/tun ./common/mobilebudget
    exit 0
fi
if [[ ${SMART_OFFLINE:-0} == 1 ]]; then
    export IOS_SMART_OUTPUT="$root/build/PortableTests/smart"
    test -f "$IOS_SMART_OUTPUT/yandex-5.json" || { echo "Run apps/ios/Scripts/test-portable.sh first" >&2; exit 1; }
    mkdir -p mobilejson
    cp "$root/Core/"{mobilejson,mobilejson_compile,geotables}.go "$suite/smart/"*_test.go mobilejson/
    go test -timeout 90s -count=1 -v -run '^TestIOSSmartDNSRoutes$' ./mobilejson
    exit 0
fi
cp "$suite/tun/"*_test.go proxy/tun/
cp "$suite/splithttp/"*_test.go transport/internet/splithttp/
go test -timeout 90s -count=1 ./transport/internet/splithttp/streamh2
if [[ ${H2_SCRATCH:-0} == 1 ]]; then
    go test -tags tunnel -c -o "$tmp/h2" ./transport/internet/splithttp
    "$tmp/h2" -test.timeout=90s -test.run '^TestMobileH2(BlockedUpload|Video|Interop)$'
    for budget in off 31MiB; do
        if [[ $budget == off ]]; then gc=100; else gc=60; fi
        echo "GOMEMLIMIT=$budget GOGC=$gc"
        GOMEMLIMIT="$budget" GOGC="$gc" AUDIT_H2_SCRATCH=1 "$tmp/h2" -test.v -test.timeout=90s -test.run '^TestAuditStreamScratch$'
    done
    exit 0
fi
if [[ ${JOURNAL:-0} == 1 ]]; then
    cp "$suite/../"{history,ipc}_test.go mobile/
    go test -timeout 90s -count=1 -tags tunnel ./mobile ./proxy/dns ./transport/internet/splithttp \
        -run '^TestMobile(History|Diagnostics|Performance|DNS|StreamUp|PacketUp|OpenStream|H2|RuntimeRequest)'
    go build -trimpath -tags tunnel -buildmode=c-archive -o "$tmp/tunnel.a" ./mobile
    # Keep the actual declarations above the Mach-only memory helpers.
    sed '/#include <mach\/mach.h>/,$d' "$root/PacketTunnel/Bridge.h" > "$tmp/bridge.h"
    swiftc -swift-version 6 -warnings-as-errors -import-objc-header "$tmp/bridge.h" \
        "$suite/JournalBridge.swift" "$root/App/Domain/VPN/"{DiagnosticExport,TunnelHistoryPage}.swift \
        "$root/Shared/TunnelJournal.swift" "$tmp/tunnel.a" -o "$tmp/bridge"
    TMPDIR="$tmp" "$tmp/bridge" "$tmp"
    exit 0
fi
go test -timeout 90s -count="${REPEATS:-1}" -v -run '^Test(Audit(H2|ShortResponse|LocalRecovery|TCPRetention|TCPReplay)|Mobile(Fragment|Upload|StreamUp|OpenStream|PacketUp|H2|RuntimeRequest).*)$' \
   ./proxy/tun ./transport/internet/splithttp
go test -c -o "$tmp/h2" ./transport/internet/splithttp
if [[ -n ${AUDIT_REPLAY:-} ]]; then
    "$tmp/h2" -test.v -test.run '^TestAuditGCReplay$' -test.timeout 90s
    exit 0
fi
for ((trial=1; trial<=${TRIALS:-1}; trial++)); do
    if ((trial % 2)); then limits=(7 10 18 24 adaptive); else limits=(adaptive 24 18 10 7); fi
    for limit in "${limits[@]}"; do
        AUDIT_MB=$limit "$tmp/h2" -test.v -test.run '^TestAuditBudget$' -test.timeout 30s
    done
done
