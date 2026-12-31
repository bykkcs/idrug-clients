#!/usr/bin/env bash
# APK_BIN=.../staging_dir/host/bin/apk android/tests/openwrt.sh OPENWRT_24_TAR_GZ OPENWRT_25_DIR
# Real package managers and rc.common in copied x86_64 rootfs images.
# No networking. Simulate ubus, an ARM64 service and optional LuCI repository calls.
set -euo pipefail
if (( $# != 2 )); then
    echo "Usage: $0 OPENWRT_24_TAR_GZ OPENWRT_25_DIR" >&2
    exit 2
fi
root=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
mkdir "$work/opkg" "$work/apk"
printf '%s  %s\n' fb3245bce37575f1fc9cc467909c37c5b12e49bf7993a34cd19893511bccf40e "$1" | sha256sum -c -
grep -q "DISTRIB_RELEASE='25.12.7'" "$2/etc/openwrt_release"
tar -xzf "$1" --no-same-owner -C "$work/opkg"
cp -a -- "$2/." "$work/apk/"
agent="$root/build/idrug-home-arm64"
ipk=$("$root/packaging/build-ipk.sh" "$agent" - "$work")
apk=$(APK_KEY_DIR="$work/signing" "$root/packaging/build-apk.sh" "$agent" - "$work")

cat >"$work/guest" <<'GUEST'
set -eu
manager=$1
release=$2
ext=$3
mkdir -p /var/run /var/lock /tmp/sysinfo /overlay /www/cgi-bin /real
if [ "$manager" = apk ]; then
    mkdir -p /etc/apk/keys
    touch /lib/apk/db/installed /etc/apk/world
    echo aarch64_cortex-a53 >/etc/apk/arch
fi
[ ! -f /www/cgi-bin/luci ] || mv /www/cgi-bin/luci /real/luci
echo mock >/etc/config/podkop
before=$(sha256sum /etc/config/*)
mv "$(command -v "$manager")" "/real/$manager"
cat >"/bin/$manager" <<'PKG'
#!/bin/sh
manager=$(basename "$0")
case "$*" in
    update|"add luci-ssl"|"install luci-ssl")
        echo "$*" >> /tmp/repo
        [ ! -e /tmp/repo-failure ] || exit 1
        [ "$1" = update ] || echo fixture >/www/cgi-bin/luci
        exit 0 ;;
esac
case "$1" in
    install|add)
        owner=/etc/idrug-home/owner.sha256
        if [ -e /tmp/refuse ]; then
            [ -s "$owner" ] && [ "$(ls -l "$owner" | cut -c1-10)" = -rw------- ] ||
                touch /tmp/unexpected
            if [ -e /tmp/replace ]; then
                mv /tmp/replace "$owner"
            fi
            exit 1
        fi
        if [ -e /tmp/hold ]; then
            touch /tmp/publishing
            while [ -e /tmp/hold ]; do sleep 1; done
        fi ;;
esac
if [ "$manager" = opkg ]; then
    set -- --add-arch all:1 --add-arch noarch:1 --add-arch x86_64:10 \
        --add-arch aarch64_cortex-a53:20 "$@"
fi
exec "/real/$manager" "$@"
PKG
cat >/bin/ubus <<'UBUS'
#!/bin/sh
case "$1 $2 $3" in
    "call system board")
        echo '{"board_name":"cudy,wr3000s-v1","model":"Cudy WR3000S v1"}' ;;
    "call network.interface.lan status")
        echo '{"ipv4-address":[{"address":"192.168.3.1","mask":24}]}' ;;
    "call network.interface dump")
        echo '{"interface":[{"interface":"lan","up":true,"l3_device":"br-lan","ipv4-address":[{"address":"192.168.3.1","mask":24}]}]}' ;;
    "call service set"|"call service delete"|"call service list")
        [ "$(jsonfilter -s "$4" -e '@.name')" = idrug-home ] || { touch /tmp/unexpected; exit 1; }
        case "$3" in
            delete) [ ! -e /tmp/running ] || rm /tmp/running ;;
            set)
                if [ "$(jsonfilter -s "$4" -e '@.instances.instance1.command[0]')" = /usr/bin/idrug-home ]; then
                    touch /tmp/running
                    cat /tmp/synthetic-tls >/etc/idrug-home/local-tls.pem
                fi ;;
            list)
                if [ -e /tmp/running ]; then
                    echo '{"idrug-home":{"instances":{"instance1":{"running":true}}}}'
                fi ;;
        esac ;;
    *) touch /tmp/unexpected; exit 1 ;;
esac
UBUS
# Replace only the symlink in the disposable rootfs, never the busybox binary.
mv /bin/netstat /real/netstat
cat >/bin/netstat <<'NETSTAT'
#!/bin/sh
echo 'tcp 0 0 0.0.0.0:19443 0.0.0.0:* LISTEN'
[ ! -f /tmp/running ] || echo 'tcp 0 0 192.168.3.1:9443 0.0.0.0:* LISTEN'
[ ! -f /tmp/busy6 ] || echo 'tcp 0 0 :::9443 :::* LISTEN'
NETSTAT
chmod 755 "/bin/$manager" /bin/ubus /bin/netstat

inspect() {
    sh -s </inspect.sh >/tmp/result
    [ "$(wc -l </tmp/result)" -eq 12 ]
    grep -Eq '^FREE=[1-9][0-9]*$' /tmp/result
    grep -Eq '^TMP=[1-9][0-9]*$' /tmp/result
    grep -qx "MANAGER=$manager" /tmp/result
    grep -qx "VERSION=$release" /tmp/result
    grep -qx 'LAN=192.168.3.1' /tmp/result
}
expect() {
    expected=$1
    shift
    rc=0
    sh -c "$(cat /install.sh)" idrug-install "$@" > /tmp/out 2>/tmp/errors || rc=$?
    if [ "$rc" -ne "$expected" ]; then
        echo "Expected $expected, got $rc for $*" >&2
        head -n 8 /tmp/errors >&2
        exit 1
    fi
    if [ "$rc" -eq 0 ]; then
        cmp /tmp/out /tmp/cert
    else
        [ ! -s /tmp/out ]
    fi
}
inspect
grep -qx 'BOARD=cudy,wr3000s-v1' /tmp/result
grep -qx 'MODEL=Cudy WR3000S v1' /tmp/result
grep -qx 'ARCH=x86_64' /tmp/result
for flag in INSTALLED OWNER LUCI BUSY; do grep -qx "$flag=0" /tmp/result; done
mv /etc/openwrt_release /real/release
printf 'VERSION_ID="%s"\nOPENWRT_ARCH="aarch64_cortex-a53"\n' "$release" >/etc/os-release
echo cudy,wr3000s-v1-ubootmod >/tmp/sysinfo/board_name
printf 'Cudy WR3000S v1 (OpenWrt U-Boot layout)\nOWNER=1\n' >/tmp/sysinfo/model
touch /tmp/busy6
inspect
grep -qx 'BOARD=cudy,wr3000s-v1-ubootmod' /tmp/result
grep -qx 'MODEL=Cudy WR3000S v1 (OpenWrt U-Boot layout)' /tmp/result
grep -qx 'ARCH=aarch64_cortex-a53' /tmp/result
grep -qx 'BUSY=1' /tmp/result
rm /tmp/busy6

cd "$(mktemp -d /tmp/idrug-home.XXXXXX)"
cp /fixture "home.$ext"
cp /public.pem idrug-home.pem
echo synthetic | sha256sum | cut -d' ' -f1 >owner.sha256
cat >/tmp/cert <<'CERT'
-----BEGIN CERTIFICATE-----
c3ludGhldGlj
-----END CERTIFICATE-----
CERT
cat /tmp/cert >/tmp/synthetic-tls
printf '%s\n' '-----BEGIN PRIVATE KEY-----' 'synthetic-only' '-----END PRIVATE KEY-----' >>/tmp/synthetic-tls
expect 10 wrong 0 0
expect 13 "$manager" 0 1
chmod 755 .
expect 10 "$manager" 0 0
chmod 700 .
touch /tmp/repo-failure
expect 11 "$manager" 1 0
[ "$(cat /tmp/repo)" = update ]
rm /tmp/repo /tmp/repo-failure
if [ "$manager" = apk ]; then
    echo invalid >idrug-home.pem
    expect 12 apk 0 0
    cp /public.pem idrug-home.pem
else
    echo invalid >home.ipk
    expect 12 opkg 0 0
    cp /fixture home.ipk
fi
dir=/etc/idrug-home
[ ! -e "$dir/owner.sha256" ]
# Clean package failure removes only the newly linked verifier. A replaced
# owner (even with identical bytes) must survive rollback.
touch /tmp/refuse
expect 12 "$manager" 0 0
[ ! -e "$dir/owner.sha256" ]
cp owner.sha256 /tmp/replace
expect 12 "$manager" 0 0
cmp "$dir/owner.sha256" owner.sha256
expect 13 "$manager" 0 0
expect 10 "$manager" 0 1
rm /tmp/refuse "$dir/owner.sha256"

# Pause the winner just before the real package operation and race a second
# phone with a different verifier and a request to add LuCI.
touch /tmp/hold
sh -c "$(cat /install.sh)" idrug-install "$manager" 0 0 > /tmp/first &
first=$!
for t in 1 2 3 4 5; do [ ! -e /tmp/publishing ] || break; sleep 1; done
[ -e /tmp/publishing ]
cmp "$dir/owner.sha256" owner.sha256
(
    second=$(mktemp -d /tmp/idrug-home.XXXXXX)
    ln "home.$ext" "$second/home.$ext"
    cp idrug-home.pem "$second"
    cd "$second"
    echo other | sha256sum | cut -d' ' -f1 >owner.sha256
    expect 10 "$manager" 1 0
)
kill -HUP "$first"
rm /tmp/hold
wait "$first"
cmp /tmp/cert /tmp/first
[ ! -e /tmp/repo ]
[ -z "$(find "$dir" -name '.installing.*')" ]
cmp "$dir/owner.sha256" owner.sha256
[ "$(ls -l "$dir/owner.sha256" | cut -c1-10)" = -rw------- ]
/etc/init.d/idrug-home enabled
inspect
for flag in INSTALLED OWNER BUSY; do grep -qx "$flag=1" /tmp/result; done
echo keep >"$dir/plan.json"
mv owner.sha256 /tmp/original
echo changed | sha256sum | cut -d' ' -f1 >owner.sha256
expect 13 "$manager" 0 0
cmp "$dir/owner.sha256" /tmp/original
rm owner.sha256
expect 0 "$manager" 1 1
inspect
grep -qx 'LUCI=1' /tmp/result
[ "$(wc -l </tmp/repo)" -eq 2 ]
grep -qx 'update' /tmp/repo
grep -Eq '^(add|install) luci-ssl$' /tmp/repo
cmp "$dir/owner.sha256" /tmp/original
sed -i '/END CERTIFICATE/d' /tmp/synthetic-tls
cp /tmp/synthetic-tls "$dir/local-tls.pem"
expect 14 "$manager" 1 1
[ "$(wc -l </tmp/repo)" -eq 2 ]
cmp "$dir/owner.sha256" /tmp/original
[ "$(cat "$dir/plan.json")" = keep ]
[ ! -e /tmp/unexpected ]
[ "$before" = "$(sha256sum /etc/config/*)" ]
if [ "$manager" = apk ]; then
    [ -z "$(ls -A /etc/apk/keys)" ]
fi
echo "PASS $release $manager probe, package failure, retry, concurrent installs, HUP, LuCI consent, TLS, UCI"
GUEST

run() {
    local manager=$1 release=$2 ext=$3 pkg=$4
    local -a extra=()
    if [[ $manager = apk ]]; then
        extra=(--tmpfs /lib/apk/db --tmpfs /etc/apk)
    fi
    # Exercise the installer's 6 MiB temporary space budget without real repositories.
    timeout 45 bwrap --unshare-all --unshare-net --uid 0 --gid 0 --die-with-parent --clearenv \
        --setenv PATH /bin:/usr/bin:/sbin:/usr/sbin --bind "$work/$manager" / \
        --dev /dev --proc /proc --size 6291456 --tmpfs /tmp "${extra[@]}" \
        --ro-bind "$root/android/bridge/inspect.sh" /inspect.sh \
        --ro-bind "$root/android/bridge/install.sh" /install.sh \
        --ro-bind "$pkg" /fixture --ro-bind "$work/idrug-home.pem" /public.pem \
        --ro-bind "$work/guest" /test /bin/sh /test "$manager" "$release" "$ext"
}
run opkg 24.10.5 ipk "$ipk"
run apk 25.12.7 apk "$apk"
