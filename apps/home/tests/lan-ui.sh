#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
GOTOOLCHAIN=${GOTOOLCHAIN:-auto} CGO_ENABLED=0 go build -trimpath -o build/lan-test .
exec unshare --user --map-root-user --net sh -ec '
 ip link set lo up
 ip addr add 192.168.53.1/24 dev lo
 ip addr add 192.168.54.1/24 dev lo
 exec node tests/lan-ui.cjs
'
