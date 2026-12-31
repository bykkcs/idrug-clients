#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
python3 scripts/compile-smart-sites.py
python3 scripts/standalone.py
for arch in arm64 amd64; do
  CGO_ENABLED=0 GOOS=linux GOARCH="$arch" go build -trimpath -ldflags="-s -w" -o "build/idrug-home-$arch" .
done
