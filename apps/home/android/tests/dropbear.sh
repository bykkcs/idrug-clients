#!/usr/bin/env bash
# OpenWrt x86_64 userspace + real ARM64 package under QEMU. No host sockets
# or credentials. Only the board/network description and procd are simulated.
set -euo pipefail
mode=normal
if [[ ${1:-} = --disconnect ]]; then
    mode=disconnect
    shift
fi
if (( $# != 2 )); then
    echo "Usage: $0 [--disconnect] OPENWRT_24_TAR_GZ OPENWRT_25_DIR" >&2
    exit 2
fi
root=$(cd "$(dirname "$0")/../.." && pwd)
qemu=${QEMU_AARCH64:-"$root/build/test-deps/usr/bin/qemu-aarch64-static"}
release="$root/build/public/api/v1/home/releases/0.18.0"
python3 "$root/scripts/release-api.py" --verify --pin "$root/android/app/src/main/assets/release.pin"
test -x "$qemu"
printf '%s  %s\n' fb3245bce37575f1fc9cc467909c37c5b12e49bf7993a34cd19893511bccf40e "$1" | sha256sum -c -
grep -q "DISTRIB_RELEASE='25.12.7'" "$2/etc/openwrt_release"
work=$(mktemp -d "$root/build/dropbear.XXXXXXXX")
trap 'rm -r -- "$work"' EXIT
(
    cd "$root/android/bridge"
    GOTOOLCHAIN=go1.27.5 GOPROXY=off CGO_ENABLED=0 \
        go build -mod=readonly -trimpath -o "$work/client" ../tests/dropbear.go
)
mkdir "$work/opkg" "$work/apk"
tar -xzf "$1" --no-same-owner -C "$work/opkg"
cp -a -- "$2/." "$work/apk/"

cat > "$work/ubus" <<'UBUS'
#!/bin/sh
set -ef
case "$1 $2 $3" in
    "call network.interface.lan status")
        echo '{"ipv4-address":[{"address":"192.168.77.1","mask":24}]}' ;;
    "call network.interface dump")
        echo '{"interface":[{"interface":"lan","up":true,"l3_device":"br-lan","ipv4-address":[{"address":"192.168.77.1","mask":24}]}]}' ;;
    "call service set"|"call service delete"|"call service list")
        [ "$(jsonfilter -s "$4" -e '@.name')" = idrug-home ] || { touch /tmp/unexpected; exit 1; }
        case "$3" in
            set)
                # The actual package's init script supplies this command.
                set -- $(jsonfilter -s "$4" -e '@.instances.instance1.command[*]')
                [ "$#" -gt 0 ] || exit 0
                [ "$1" = /usr/bin/idrug-home ] || exit 1
                # A real procd never inherits the installer or rc.common locks.
                setsid /lab/qemu -cpu cortex-a53 "$@" 9>&- 1000>&- </dev/null >/tmp/service-log 2>&1 &
                echo "$!" > /tmp/agent-pid
                if [ -e /tmp/hold ]; then
                    touch /tmp/publishing
                    while [ -e /tmp/hold ]; do sleep 1; done
                fi ;;
            list)
                if [ -f /tmp/agent-pid ] && kill -0 "$(cat /tmp/agent-pid)" 2>/dev/null; then
                    echo '{"idrug-home":{"instances":{"instance1":{"running":true}}}}'
                fi ;;
            delete) [ ! -f /tmp/agent-pid ] || exit 1 ;;
        esac ;;
    *) touch /tmp/unexpected; exit 1 ;;
esac
UBUS
chmod 0755 "$work/ubus"

cat > "$work/guest" <<'GUEST'
set -eu
manager=$1
ext=$2
mkdir -p /var/lock /var/run /tmp/sysinfo /overlay /etc/dropbear /www/cgi-bin
# This is the namespace's sole loopback interface; it has no external route.
ip link set dev lo down
ip link set dev lo name br-lan
ip link set dev br-lan up
ip addr add 192.168.77.1/24 dev br-lan
[ "$(ip link | grep -c '^[0-9]')" -eq 1 ]
[ -z "$(ip route show default)" ]
echo "cudy,wr3000s-v1" >/tmp/sysinfo/board_name
echo "Cudy WR3000S v1" >/tmp/sysinfo/model
sed -i "s/^DISTRIB_ARCH=.*/DISTRIB_ARCH='aarch64_cortex-a53'/" /etc/openwrt_release
echo '0 02:56:00:00:00:01 192.168.77.45 TV *' >/tmp/dhcp.leases
[ -f /www/cgi-bin/luci ] || echo fixture >/www/cgi-bin/luci
if [ "$manager" = apk ]; then
    mkdir -p /etc/apk/keys
    touch /lib/apk/db/installed /etc/apk/world
    echo aarch64_cortex-a53 >/etc/apk/arch
else
    echo 'arch aarch64_cortex-a53 20' >>/etc/opkg.conf
fi
before=$(sha256sum /etc/config/*)
dropbearkey -t ed25519 -f /etc/dropbear/testkey >/dev/null 2>&1
dropbearkey -y -f /etc/dropbear/testkey | grep '^ssh-ed25519 ' >/tmp/host.pub
dropbear -V
dropbear -F -E -j -k -r /etc/dropbear/testkey -p 192.168.77.1:2222 2>/tmp/dropbear-log &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
for t in 1 2 3 4 5; do
    netstat -ltn | grep -q '192.168.77.1:2222 ' && break
    sleep 1
done
/lab/client "$manager" "$ext" "$3"
[ "$before" = "$(sha256sum /etc/config/*)" ]
[ ! -e /tmp/unexpected ]
[ -L /etc/rc.d/S95idrug-home ]
[ "$(ls -l /etc/idrug-home/owner.sha256 | cut -c1-10)" = -rw------- ]
[ "$(ls -l /etc/idrug-home/local-tls.pem | cut -c1-10)" = -rw------- ]
[ "$(ls -l /etc/idrug-home/plan.json | cut -c1-10)" = -rw------- ]
[ -z "$(find /tmp -maxdepth 1 -name 'idrug-home.??????')" ]
[ -z "$(find /etc/idrug-home -name '.installing.*')" ]
if [ -f /lab/engine.tar.gz ]; then
    cmp -s /lab/engine.tar.gz /etc/idrug-home/engine-linux-arm64.tar.gz
    [ "$(ls -l /etc/idrug-home/engine-linux-arm64.tar.gz | cut -c1-10)" = -rw------- ]
    echo "PASS $manager engine pin, storage and permissions"
fi
if [ "$manager" = apk ]; then
    [ -z "$(ls -A /etc/apk/keys)" ]
fi
echo "PASS $manager permissions, autostart, UCI, trust and upload cleanup"
GUEST
run() {
    local manager=$1 ext=$2
    local -a extra=()
    if [[ $manager = apk ]]; then
        extra=(--tmpfs /lib/apk/db --tmpfs /etc/apk)
    fi
    (
        umask 077
        openssl rand -hex 18 > "$work/password"
        openssl passwd -6 -stdin < "$work/password" |
            awk '{print "root:" $1 ":19500:0:99999:7:::"}' > "$work/shadow"
    )
    if [[ -n ${IDRUG_TEST_ENGINE:-} ]]; then
        printf '%s  %s\n' f13ce6083fe43ffbbc748a41f29d5fbc3e5cab58ce515934768b49bb0f85c570 "$IDRUG_TEST_ENGINE" | sha256sum -c -
        extra+=(--ro-bind "$IDRUG_TEST_ENGINE" /lab/engine.tar.gz)
    fi
    # Fresh phones reserve 72 MiB for a compatible engine plus package files.
    timeout 115 bwrap --unshare-all --unshare-net --uid 0 --gid 0 --die-with-parent --clearenv \
        --cap-add CAP_NET_ADMIN --cap-add CAP_NET_RAW --cap-add CAP_SETUID --cap-add CAP_SETGID \
        --setenv PATH /bin:/usr/bin:/sbin:/usr/sbin --bind "$work/$manager" / \
        --dev /dev --proc /proc --size 100663296 --tmpfs /tmp "${extra[@]}" \
        --ro-bind "$work/guest" /lab/guest --ro-bind "$work/client" /lab/client \
        --ro-bind "$work/ubus" /bin/ubus --ro-bind "$qemu" /lab/qemu \
        --ro-bind "$work/password" /lab/password --ro-bind "$work/shadow" /etc/shadow \
        --ro-bind "$release/home.$ext" "/lab/home.$ext" \
        --ro-bind "$release/idrug-home.pem" /lab/idrug-home.pem \
        /bin/sh /lab/guest "$manager" "$ext" "$mode"
}
run opkg ipk
run apk apk
