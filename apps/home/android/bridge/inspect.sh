#!/bin/sh
# Read-only probe. The caller validates every field before uploading anything.
export PATH=/bin:/usr/bin:/sbin:/usr/sbin LC_ALL=C
exec 2>/dev/null

field() {
    # Never let a model string introduce a second protocol field.
    printf '%s=' "$1"
    printf '%s\n' "$2" | awk 'NR == 1 { gsub(/[[:cntrl:]]/, " "); print; exit }'
}
release_field() {
    # Parse the release data without evaluating shell expressions.
    awk -F= -v key="$1" '$1 == key { gsub(/["\047]/, "", $2); print $2; exit }' "$2"
}
available() {
    df -kP "$1" | awk 'NR == 2 && $4 ~ /^[0-9]+$/ { n = $4 } END { print n ? n : 0 }'
}

board=$(head -n 1 /tmp/sysinfo/board_name)
model=$(head -n 1 /tmp/sysinfo/model)
if [ -z "$board" ] || [ -z "$model" ]; then
    info=$(ubus call system board)
    [ -n "$board" ] || board=$(jsonfilter -s "$info" -e '@.board_name')
    [ -n "$model" ] || model=$(jsonfilter -s "$info" -e '@.model')
fi
version=$(release_field DISTRIB_RELEASE /etc/openwrt_release)
arch=$(release_field DISTRIB_ARCH /etc/openwrt_release)
[ -n "$version" ] || version=$(release_field VERSION_ID /etc/os-release)
[ -n "$arch" ] || arch=$(release_field OPENWRT_ARCH /etc/os-release)

manager=
installed=0
if command -v apk >/dev/null; then
    manager=apk
    grep -qx 'P:idrug-home' /lib/apk/db/installed && installed=1
elif command -v opkg >/dev/null; then
    manager=opkg
    awk '/^Package:/ { ours = ($2 == "idrug-home") }
         ours && /^Status:/ && $NF == "installed" { found = 1 }
         END { exit !found }' /usr/lib/opkg/status && installed=1
fi
luci=0
[ ! -f /www/cgi-bin/luci ] || luci=1
owner=0
if [ -e /etc/idrug-home/owner.sha256 ] || [ -L /etc/idrug-home/owner.sha256 ]; then
    owner=1
fi
busy=1
if tcp=$(netstat -ltn); then
    busy=$(printf '%s\n' "$tcp" | awk '$4 ~ /:9443$/ { found = 1 } END { print found ? 1 : 0 }')
fi
lan=$(ubus call network.interface.lan status | jsonfilter -e '@["ipv4-address"][0].address')

field BOARD "$board"
field MODEL "$model"
field VERSION "$version"
field ARCH "$arch"
field MANAGER "$manager"
field LUCI "$luci"
field INSTALLED "$installed"
field OWNER "$owner"
field FREE "$(available /overlay)"
field TMP "$(available /tmp)"
field BUSY "$busy"
field LAN "$lan"

# The bridge supplies this probe. Standalone legacy callers still receive
# the original twelve fields.
if command -v idrug_has_engine >/dev/null; then
    needs=1
    case "$board" in
        cudy,wr3000s-v1|cudy,wr3000s-v1-ubootmod)
            idrug_has_engine && needs=0 ;;
    esac
    field NEEDS_ENGINE "$needs"
fi
