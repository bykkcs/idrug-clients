#!/usr/bin/env bash
# Real OpenWrt apk in a read-only guest. No install or host/device key changes.
set -euo pipefail
if (( $# != 3 )); then
    echo "Usage: $0 OPENWRT_X86_ROOTFS PACKAGE PUBLIC_PEM" >&2
    exit 2
fi
exec timeout 20 bwrap --unshare-all --die-with-parent --clearenv \
    --setenv PATH /bin:/usr/bin:/sbin:/usr/sbin --ro-bind "$(realpath "$1")" / \
    --dev /dev --proc /proc --tmpfs /tmp \
    --ro-bind "$(realpath "$2")" /tmp/upload.apk \
    --ro-bind "$(realpath "$3")" /tmp/public/idrug-home.pem \
    /bin/sh -eu <<'GUEST'
apk --version
if apk verify /tmp/upload.apk >/tmp/check 2>&1; then
    echo "Expected the stock OpenWrt trust store to reject the private package" >&2
    exit 1
fi
grep 'UNTRUSTED signature' /tmp/check
apk verify --keys-dir /tmp/public /tmp/upload.apk

# Simulate a fresh ARM64 target database in tmpfs. The x86 host binaries
# cannot be used as AArch64 dependency metadata. No services are executed.
root=/tmp/target
mkdir -p "$root/etc/apk/keys" "$root/etc/apk/cache" "$root/lib/apk/db"
touch "$root/lib/apk/db/installed" "$root/etc/apk/world"
echo aarch64_cortex-a53 > "$root/etc/apk/arch"
cp /tmp/public/idrug-home.pem "$root/etc/apk/keys/"
apk add --no-network --simulate --cache-packages --root "$root" /tmp/upload.apk
test ! -e "$root/usr/bin/idrug-home"
test ! -s "$root/lib/apk/db/installed"
GUEST
