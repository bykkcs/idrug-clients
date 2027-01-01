#!/usr/bin/env bash
# OpenWrt 24.10, GNU tar + gzip. Run after building the ARM64 agent.
set -euo pipefail
export LC_ALL=C
umask 077
here=$(cd -- "$(dirname -- "$0")" && pwd)
build="$here/../build"
if (( $# != 0 && $# != 3 )); then
    echo "Usage: $0 [AGENT_BINARY OWNER_SHA256 OUTPUT_DIR]" >&2
    exit 2
fi
agent=${1:-"$build/idrug-home-arm64"}
owner=${2:-"$build/private/owner.sha256"}
out=${3:-"$build"}
name=idrug-home
version=0.18.0-1
arch=aarch64_cortex-a53
filename="${name}_${version}_${arch}.ipk"
mkdir -p -- "$out"
work=$(mktemp -d "$out/.ipk.XXXXXXXX")
trap 'rm -r -- "$work"' EXIT
"$here/stage.sh" "$work/data" "$agent" "$owner"

# OpenWrt opkg uses an outer tar.gz with these three members.
archive() {
    local src=$1
    shift
    tar --format=gnu --numeric-owner --owner=0 --group=0 --sort=name \
        --mtime="@${SOURCE_DATE_EPOCH:-0}" -C "$src" -cf - "$@" | gzip -n -9
}

archive "$work/data" . > "$work/data.tar.gz"
size=$(gzip -dc "$work/data.tar.gz" | wc -c)
mkdir -m 0755 "$work/control"
cat > "$work/control/control" <<EOF
Package: $name
Version: $version
Architecture: $arch
Maintainer: iDrug
Section: net
Priority: optional
Installed-Size: $size
Description: iDrug Home local HTTPS dashboard and route planner
EOF
# Touch only our own service. No network edits, UCI commits or LuCI hooks.
cat > "$work/control/postinst" <<'EOF'
#!/bin/sh
init=/etc/init.d/idrug-home
if [ -n "$IPKG_INSTROOT" ]; then
    exec /bin/sh "$IPKG_INSTROOT/etc/rc.common" "$IPKG_INSTROOT$init" enable
fi
if [ "$PKG_UPGRADE" != 1 ]; then
    "$init" enable || exit 1
fi
if "$init" enabled; then
    "$init" start
fi
EOF
cat > "$work/control/prerm" <<'EOF'
#!/bin/sh
init=/etc/init.d/idrug-home
if [ -n "$IPKG_INSTROOT" ]; then
    exec /bin/sh "$IPKG_INSTROOT/etc/rc.common" "$IPKG_INSTROOT$init" disable
fi
"$init" stop
if [ "$PKG_UPGRADE" != 1 ]; then
    "$init" disable
fi
EOF
chmod 0644 "$work/control/control"
chmod 0755 "$work/control/postinst" "$work/control/prerm"
archive "$work/control" . > "$work/control.tar.gz"
printf '2.0\n' > "$work/debian-binary"
chmod 0644 "$work/debian-binary" "$work/control.tar.gz" "$work/data.tar.gz"
archive "$work" ./debian-binary ./data.tar.gz ./control.tar.gz > "$work/$filename"
chmod 0600 "$work/$filename"
mv -- "$work/$filename" "$out/$filename"
printf '%s\n' "$out/$filename"
