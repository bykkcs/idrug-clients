#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
python3 scripts/standalone.py
tmp="$(mktemp -d)"
trap 'if [ -n "${demo:-}" ]; then kill "$demo" || true; fi; if [ -n "${live:-}" ]; then kill "$live" || true; fi; rm -rf -- "$tmp"' EXIT
go build -o "$tmp/server" .
printf '0 02:ac:01:02:03:04 192.168.3.8 TV *\n' > "$tmp/leases"
"$tmp/server" -port 19081 &
demo=$!
"$tmp/server" -port 19082 -iface lo -leases "$tmp/leases" &
live=$!
sleep 0.3
kill -0 "$demo"
kill -0 "$live"
export BASE_URL=http://127.0.0.1:19081/ FIXTURE_URL=http://127.0.0.1:19082/
node tests/smart-view.cjs
node tests/smart-layout.cjs
node tests/usage.cjs
node tests/device-traffic.cjs
node tests/history.cjs
node tests/network-wifi.cjs
node tests/settings.cjs
node tests/backup.cjs
