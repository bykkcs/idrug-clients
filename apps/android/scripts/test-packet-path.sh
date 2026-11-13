#!/usr/bin/env bash
# Host-only production packet path. No ADB, Android device, root or external peers.
set -euo pipefail
project_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$project_dir"
fixture_dir=${IDRUG_PACKET_BUILD_DIR:-$(mktemp -d /tmp/idrug-packet-path.XXXXXX)}
mkdir -p "$fixture_dir"
fixture_dir=$(realpath "$fixture_dir")
export GOMAXPROCS=${GOMAXPROCS:-2} GOFLAGS=${GOFLAGS:--p=2}
bash scripts/build-patched-xray.sh test
export GOROOT="$project_dir/ui/build/android-go-boottime/go1.27.3"
export GOTOOLCHAIN=local PATH="$GOROOT/bin:$PATH"
python3 - "$project_dir/ui/src/main/jni/hev-socks5-tunnel" "$fixture_dir/hev" <<'PY'
import shutil,sys
shutil.copytree(sys.argv[1],sys.argv[2],dirs_exist_ok=True,
               ignore=shutil.ignore_patterns('.git','build','bin','*.o','*.dep'))
PY
make -C "$fixture_dir/hev" -j2 static CFLAGS=-g
cc -g -O1 -I"$fixture_dir/hev/src" ui/src/test/native/hev_packet_runner.c \
    -L"$fixture_dir/hev/bin" -lhev-socks5-tunnel \
    -L"$fixture_dir/hev/third-part/yaml/bin" -lyaml \
    -L"$fixture_dir/hev/third-part/lwip/bin" -llwip \
    -L"$fixture_dir/hev/third-part/hev-task-system/bin" -lhev-task-system \
    -pthread -o "$fixture_dir/hev-runner"
race_flag=()
if [[ ${IDRUG_PACKET_RACE:-1} == 1 ]]; then race_flag=(-race); fi
(cd ui/build/patched-xray-26.10.21/libxray && \
 go build "${race_flag[@]}" -ldflags=-checklinkname=0 -o "$fixture_dir/xray-runner" \
 "$project_dir/ui/src/test/native/xray_packet_runner.go")
if [[ ${1:-} != --build-only ]]; then
    python3 ui/src/test/native/packet_path_integration.py "$fixture_dir" --pipeline
    python3 ui/src/test/native/hev_ipv6_extensions_test.py "$fixture_dir"
    python3 ui/src/test/native/hev_ipv4_fragment_test.py "$fixture_dir"
    python3 ui/src/test/native/hev_handshake_deadline_test.py "$fixture_dir"
    for protocol in raw ws grpc xhttp; do
        transport_dir="$fixture_dir/transports/$protocol"
        mkdir -p "$transport_dir"
        cp "$fixture_dir/hev-runner" "$fixture_dir/xray-runner" "$transport_dir/"
        python3 ui/src/test/native/xray_transport_packet_test.py "$transport_dir" --protocol "$protocol"
    done
fi
printf 'Packet fixture artifacts: %s\n' "$fixture_dir"
