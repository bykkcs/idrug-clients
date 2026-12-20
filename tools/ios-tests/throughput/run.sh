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

# Reuse the production patch sequence through patch-retry.py. Stop before
# the first module/network operation or Apple build command in that section.
python3 - "$root/Core/build.sh" > "$tmp/prepare.sh" <<'PY'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
start = source.index('patches="$root/../android/scripts/xray-patches"')
end = source.index('python3 "$root/Core/patch-retry.py"', start)
print(source[start:source.index('\n', end)])
PY
export root
bash -eu -o pipefail "$tmp/prepare.sh" > "$tmp/patch.log" || { tail -20 "$tmp/patch.log"; exit 1; }
# Same Linux adaptation as ios-portable.yml. No physical TUN is created.
sed -i 's/^func NewTun(/func newLinuxTun(/' proxy/tun/tun_linux.go
cp "$suite/tun/"*_test.go proxy/tun/
cp "$suite/splithttp/"*_test.go transport/internet/splithttp/
go test -timeout 90s -count="${REPEATS:-1}" -v -run '^Test(Audit(H2|ShortResponse|LocalRecovery|TCPRetention|TCPReplay)|MobileUpload.*)$' \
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
