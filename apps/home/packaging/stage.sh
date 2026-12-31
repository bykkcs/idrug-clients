#!/bin/sh
# Shared payload for opkg and apk. Only explicit inputs are copied.
set -eu
export LC_ALL=C
if [ "$#" -ne 3 ]; then
    echo "Usage: $0 DESTDIR AGENT_BINARY OWNER_SHA256" >&2
    exit 2
fi
root=$1
agent=$2
owner=$3
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ -z "$root" ] || [ -L "$root" ] || { [ -d "$root" ] && [ -n "$(ls -A -- "$root")" ]; }; then
    echo "DESTDIR must be a fresh, empty staging directory" >&2
    exit 1
fi
# ELF64, little-endian, EM_AARCH64. Never silently package the host binary.
if [ ! -f "$agent" ] || [ "$(od -An -tx1 -N6 "$agent" | tr -d ' \n')" != 7f454c460201 ] ||
   [ "$(od -An -tx1 -j18 -N2 "$agent" | tr -d ' \n')" != b700 ]; then
    echo "Expected a Linux ARM64 agent binary" >&2
    exit 1
fi
# "-" stages a generic phone installer. The service stays offline until
# the installer provisions a unique verifier over authenticated SSH.
if [ "$owner" != "-" ] && { [ ! -f "$owner" ] || [ "$(wc -c <"$owner")" -ne 65 ] ||
   [ "$(wc -l <"$owner")" -ne 1 ] || ! grep -Eq '^[0-9a-fA-F]{64}$' "$owner"; }; then
    echo "Expected a SHA-256 digest file (64 hex digits and one newline)" >&2
    exit 1
fi
install -d -m 0755 "$root" "$root/usr" "$root/usr/bin" "$root/etc" "$root/etc/init.d"
install -d -m 0700 "$root/etc/idrug-home"
install -m 0755 "$agent" "$root/usr/bin/idrug-home"
install -m 0755 "$here/idrug-home.init" "$root/etc/init.d/idrug-home"
if [ "$owner" != "-" ]; then
    install -m 0600 "$owner" "$root/etc/idrug-home/owner.sha256"
fi
