#!/usr/bin/env bash
# OpenWrt 25.12 ImageBuilder host tools. See apk/README.md for setup.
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
version=0.18.0-r1
arch=aarch64_cortex-a53
filename="$name-$version.apk"

: "${APK_BIN:?Set APK_BIN to the ImageBuilder staging_dir/host/bin/apk wrapper}"
apk=$(realpath -- "$APK_BIN")
STAGING_DIR_HOST=$(dirname -- "$(dirname -- "$apk")")
export STAGING_DIR_HOST
fakeroot="$STAGING_DIR_HOST/bin/fakeroot"
if [[ ! -x "$apk" || ! -x "$fakeroot" || ! -f "$STAGING_DIR_HOST/lib/libfakeroot.so" ]]; then
    echo "Use a complete OpenWrt ImageBuilder staging_dir/host" >&2
    exit 1
fi

mkdir -p -- "$out"
out=$(cd -- "$out" && pwd)
work=$(mktemp -d "$out/.apk.XXXXXXXX")
trap 'rm -r -- "$work"' EXIT
"$here/stage.sh" "$work/data" "$agent" "$owner"

# A local signing identity is reused across builds. Never include the private
# directory in an archive. Only the public PEM is copied to the output.
keydir=${APK_KEY_DIR:-"$build/private/keys"}
key="$keydir/$name.key"
mkdir -p -m 0700 -- "$keydir"
if [[ -L "$keydir" || $(stat -c '%a' "$keydir") != 700 ]]; then
    echo "Expected a private signing directory with mode 0700" >&2
    exit 1
fi
if [[ ! -e "$key" ]]; then
    if [[ -e "$out/$name.pem" ]]; then
        echo "Signing key missing. Restore the original key before rebuilding." >&2
        exit 1
    fi
    ( set -o noclobber; : > "$key" )
    chmod 0600 "$key"
    openssl ecparam -name prime256v1 -genkey -noout -out "$key"
fi
if [[ ! -f "$key" || -L "$key" || $(stat -c '%a' "$key") != 600 ]]; then
    echo "Expected a private signing key with mode 0600" >&2
    exit 1
fi
mkdir "$work/public"
openssl pkey -in "$key" -pubout -out "$work/public/$name.pem"
if [[ -e "$out/$name.pem" ]] && ! cmp -s "$work/public/$name.pem" "$out/$name.pem"; then
    echo "Signing key does not match the previous public key" >&2
    exit 1
fi

# Use the matching fakeroot from ImageBuilder. The system version can silently
# emit the workstation's account name in the archive instead of root.
"$fakeroot" "$apk" mkpkg --no-xattrs \
    --info "name:$name" --info "version:$version" --info "arch:$arch" \
    --info "description:iDrug Home local HTTPS dashboard and route planner" \
    --info "maintainer:iDrug" --info "origin:$name" \
    --script "post-install:$here/apk/post-install" \
    --script "post-upgrade:$here/apk/post-upgrade" \
    --script "pre-deinstall:$here/apk/pre-deinstall" \
    --files "$work/data" --sign-key "$key" --output "$work/$filename"

"$apk" verify --keys-dir "$work/public" "$work/$filename" >&2
"$apk" adbdump "$work/$filename" | awk '
    $1 == "user:" || $1 == "group:" { if ($2 != "root") exit 1; count++ }
    END { if (!count) exit 1 }
'
mkdir "$work/check"
"$apk" extract --keys-dir "$work/public" --no-chown --destination "$work/check" "$work/$filename" >&2
diff --brief --recursive "$work/data" "$work/check"
chmod 0600 "$work/$filename"
chmod 0644 "$work/public/$name.pem"
mv -- "$work/public/$name.pem" "$out/$name.pem"
mv -- "$work/$filename" "$out/$filename"
printf '%s\n' "$out/$filename"
