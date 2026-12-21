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
cp "$suite/tun/"*_test.go proxy/tun/
cp "$suite/splithttp/"*_test.go transport/internet/splithttp/
if [[ ${H2_SCRATCH:-0} == 1 || ${JOURNAL:-0} == 1 ]]; then
    # A Go downloaded as a module may live inside the module cache. Go
    # disallows overlays there, so exercise a private copy in that case.
    case "$(go env GOROOT)" in
        "$(go env GOMODCACHE)"/*)
            cp -R "$(go env GOROOT)" "$tmp/goroot"
            chmod -R u+w "$tmp/goroot"
            export GOROOT="$tmp/goroot"
            export PATH="$GOROOT/bin:$PATH"
            ;;
    esac
    python3 "$root/Core/prepare-h2-overlay.py" "$tmp/h2-overlay"
    overlay="-overlay=$tmp/h2-overlay/overlay.json"
fi
if [[ ${H2_SCRATCH:-0} == 1 ]]; then
    go test -tags tunnel -c -o "$tmp/h2-524288" ./transport/internet/splithttp
    go test "$overlay" -tags tunnel -c -o "$tmp/h2-1024" ./transport/internet/splithttp
    # Apply the budget to the fixtures only. The compiler and host Go
    # environment must not inherit the tunnel's runtime settings.
    for budget in off 31MiB; do
        if [[ $budget == off ]]; then gc=100; else gc=60; fi
        echo "GOMEMLIMIT=$budget GOGC=$gc"
        for size in 524288 1024; do
            GOMEMLIMIT="$budget" GOGC="$gc" AUDIT_H2_SCRATCH="$size" \
                "$tmp/h2-$size" -test.v -test.timeout=90s -test.run '^TestAuditStreamScratch$'
        done
    done
    exit 0
fi
if [[ ${JOURNAL:-0} == 1 ]]; then
    cp "$suite/../"{history,ipc}_test.go mobile/
    go test "$overlay" -timeout 90s -count=1 -tags tunnel ./mobile ./proxy/dns ./transport/internet/splithttp \
        -run '^TestMobile(History|Diagnostics|Performance|DNS|StreamUp|PacketUp|OpenStream|H2|RuntimeRequest)'
    go build "$overlay" -trimpath -tags tunnel -buildmode=c-archive -o "$tmp/tunnel.a" ./mobile
    # Keep the actual declarations above the Mach-only memory helpers.
    sed '/#include <mach\/mach.h>/,$d' "$root/PacketTunnel/Bridge.h" > "$tmp/bridge.h"
    swiftc -swift-version 6 -warnings-as-errors -import-objc-header "$tmp/bridge.h" \
        "$suite/JournalBridge.swift" "$root/App/Domain/VPN/"{DiagnosticExport,TunnelHistoryPage}.swift \
        "$root/Shared/TunnelJournal.swift" "$tmp/tunnel.a" -o "$tmp/bridge"
    TMPDIR="$tmp" "$tmp/bridge" "$tmp"
    exit 0
fi
go test -timeout 90s -count="${REPEATS:-1}" -v -run '^Test(Audit(H2|ShortResponse|LocalRecovery|TCPRetention|TCPReplay)|Mobile(Upload|StreamUp|OpenStream|PacketUp|H2|RuntimeRequest).*)$' \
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
