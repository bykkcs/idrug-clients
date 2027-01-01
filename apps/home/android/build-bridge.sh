#!/usr/bin/env bash
# Compile in a private copy so gomobile's build-only dependencies stay isolated.
set -euo pipefail
cd "$(dirname "$0")"
base=$PWD
mkdir -p build app/libs
work=$(mktemp -d "$base/build/mobile.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
cp bridge/{*.go,*.sh,go.mod,go.sum} "$work/"
cd "$work"
mobile=v0.0.0-20261210021432-8278c22f72ca
go mod edit -require="golang.org/x/mobile@$mobile"
go get "golang.org/x/mobile/bind@$mobile"
case "${IDRUG_IMAGE_BENCH:-0}" in
  0) imageflags="" ;;
  1) imageflags="-X idrug.local/bridge.imageClaimMode=bench-only" ;;
  *) echo "IDRUG_IMAGE_BENCH must be 0 or 1" >&2; exit 1 ;;
esac
gomobile bind -androidapi 29 -target=android/arm64,android/arm,android/amd64 -trimpath -ldflags="-s -w $imageflags -extldflags=-Wl,-z,max-page-size=16384" -o "$base/app/libs/bridge.aar" .
