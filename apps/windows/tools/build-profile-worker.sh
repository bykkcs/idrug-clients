#!/usr/bin/env bash
# Build the Windows profile worker in a staging folder. No service registration.
set -euo pipefail
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
out=$(realpath -m -- "${1:?Specify a staging directory}/VpnBroker.exe")
mkdir -p -- "$(dirname -- "$out")"
pin=$(python3 -c 'import json,re,sys
pin=json.load(open(sys.argv[1]))["xray"]["sha256"]
if not re.fullmatch("[0-9a-f]{64}",pin): raise SystemExit("Invalid Xray digest")
print(pin)' "$root/resources/windows-cores.json")
cd "$root/engine-build/profile-worker"
export GOTOOLCHAIN=go1.27.5 GOOS=windows GOARCH=amd64 GOAMD64=v1 CGO_ENABLED=0 GOWORK=off
go build -buildvcs=false -mod=readonly -trimpath -ldflags="-s -w -X main.pinnedXray=$pin" -o "$out" .
sha256sum "$out"
