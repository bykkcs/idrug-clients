#!/usr/bin/env bash
# Host: Linux x86_64, Bubblewrap, bash, GNU tar, gzip. No downloads or sudo.
# Pass the official openwrt-24.10.5-x86-64-rootfs.tar.gz file as argument 1.
# For apk pass --apk and a trusted, unpacked OpenWrt 25.12.7 x86-64 rootfs.
# We test opkg/apk, rc.common, netifd helpers and procd JSON. ubus is simulated.
# The ARM64 agent is staged only. Its execution is covered by arm64-smoke.sh.
set -euo pipefail
format=ipk
if [[ ${1:-} == --apk ]]; then
    format=apk
    shift
fi
if (( $# < 1 || $# > 2 )); then
    echo "Usage: $0 OPENWRT_24_10_5_X86_64_ROOTFS_TAR_GZ [ARM64_AGENT]" >&2
    echo "       $0 --apk OPENWRT_25_12_7_X86_64_ROOTFS_DIRECTORY [ARM64_AGENT]" >&2
    exit 2
fi
here=$(cd -- "$(dirname -- "$0")" && pwd)
image=$(realpath "$1")
agent=${2:-"$here/../build/idrug-home-arm64"}
work=$(mktemp -d)
trap 'rm -r -- "$work"' EXIT
mkdir "$work/guest"
printf 'synthetic-only' | sha256sum | cut -d' ' -f1 > "$work/fixture.sha256"
extra=()
if [[ $format == apk ]]; then
    grep -q "DISTRIB_RELEASE='25.12.7'" "$image/etc/openwrt_release"
    cp -a -- "$image/." "$work/guest/"
    pkg=$(APK_KEY_DIR="$work/keys" "$here/build-apk.sh" "$agent" "$work/fixture.sha256" "$work")
    # Keep the host, original rootfs and stock trust store unchanged. In the
    # sandbox only, give the real apk tool a clean ARM64 target database.
    extra=(--tmpfs /lib/apk/db --tmpfs /etc/apk --ro-bind "$work/idrug-home.pem" /test-key.pem)
else
    sum=fb3245bce37575f1fc9cc467909c37c5b12e49bf7993a34cd19893511bccf40e
    printf '%s  %s\n' "$sum" "$image" | sha256sum -c -
    tar -xzf "$image" --no-same-owner -C "$work/guest"
    pkg=$("$here/build-ipk.sh" "$agent" "$work/fixture.sha256" "$work")
fi

cat > "$work/ubus" <<'GUEST'
#!/bin/sh
# Record denied operations even if a hook ignores the command's exit code.
deny() {
    echo 'Unexpected ubus operation or procd target' > /tmp/foreign-action
    exit 1
}
case "$1 $2 $3" in
    "call network.interface dump") cat /tmp/network ;;
    "call service set"|"call service delete")
        [ "$(jsonfilter -s "$4" -e '@.name')" = idrug-home ] || deny
        if [ "$3" = set ]; then
            printf '%s\n' "$4" >/tmp/service
        else
            printf '%s\n' "$4" >/tmp/removed
        fi ;;
    *) deny ;;
esac
GUEST
chmod 0755 "$work/ubus"

cat > "$work/test" <<'GUEST'
set -eu
mkdir -p /var/lock /var/run /overlay
# Keep the release defaults wherever present. A stock rootfs has not run
# firstboot yet, so seed the remaining configs only inside this sandbox.
for name in podkop luci uhttpd network firewall dhcp wireless; do
    if [ ! -f "/etc/config/$name" ]; then
        printf "config fixture 'preserve'\n\toption name '%s'\n" "$name" > "/etc/config/$name"
    fi
done
if [ ! -e /etc/init.d/podkop ]; then
    printf '%s\n' '#!/bin/sh' 'echo podkop > /tmp/foreign-action' 'exit 1' > /etc/init.d/podkop
    chmod 0755 /etc/init.d/podkop
    ln -s ../init.d/podkop /etc/rc.d/S91podkop
fi
# Check additions/removals as well as file contents. Exclude only the
# expected new service and its two startup links.
manifest() {
    sha256sum /etc/config/* /etc/init.d/* | grep -v ' /etc/init.d/idrug-home$'
    for link in /etc/rc.d/*; do
        case "$link" in
            /etc/rc.d/S95idrug-home|/etc/rc.d/K10idrug-home) continue ;;
        esac
        printf '%s %s\n' "$link" "$(readlink "$link")"
    done
}
before=$(manifest)
unchanged() {
    if [ -e /tmp/foreign-action ] || [ "$before" != "$(manifest)" ]; then
        echo "Unexpected change to existing router configuration or service during $1" >&2
        exit 1
    fi
}
reload() {
    : >/tmp/service
    "$init" reload
    [ -s /tmp/service ]
    unchanged reload
}
pkg() {
    opkg --add-arch all:1 --add-arch noarch:1 --add-arch x86_64:10 \
        --add-arch aarch64_cortex-a53:20 "$@"
}
network() {
    cat >/tmp/network <<EOF
{"interface":[
{"interface":"lan","up":$1,"l3_device":"br-lan","ipv4-address":[{"address":"$2","mask":$3}]},
{"interface":"wan","up":$4,"l3_device":"pppoe-wan"}]}
EOF
}
field() { jsonfilter -i /tmp/service -e "$1"; }
command_line() { field '@.instances.instance1.command[*]' | tr '\n' ' '; }
expect_empty() {
    if grep -q instance1 /tmp/service; then
        cat /tmp/service >&2
        exit 1
    fi
    grep -q '"lan"' /tmp/service
    grep -q '"wan"' /tmp/service
}
init=/etc/init.d/idrug-home
dir=/etc/idrug-home
network true 192.168.3.1 24 true
if [ -e /fixture.apk ]; then
    mkdir -p /etc/apk/keys /etc/apk/cache
    cp /test-key.pem /etc/apk/keys/idrug-home.pem
    touch /lib/apk/db/installed /etc/apk/world
    echo aarch64_cortex-a53 >/etc/apk/arch
    apk add --no-network --cache-packages /fixture.apk
    grep -q '^P:idrug-home$' /lib/apk/db/installed
else
    pkg install /fixture.ipk
    pkg status idrug-home | grep 'Status: install user installed'
fi
unchanged install
"$init" enabled
[ -x /usr/bin/idrug-home ]
[ -x "$init" ]
[ -L /etc/rc.d/S95idrug-home ]
[ -L /etc/rc.d/K10idrug-home ]
[ "$(ls -ld "$dir" | cut -c1-10)" = drwx------ ]
[ "$(ls -l "$dir/owner.sha256" | cut -c1-10)" = -rw------- ]
[ "$(command_line)" = "/usr/bin/idrug-home -lan 192.168.3.1/24 -lan-device br-lan -port 9443 -iface pppoe-wan -owner $dir/owner.sha256 -tls-dir $dir -state $dir/plan.json " ]
[ "$(field '@.instances.instance1.stdout')" = true ]
[ "$(field '@.instances.instance1.stderr')" = true ]
installed=$(command_line)
: >/tmp/service
"$init" start
[ "$(command_line)" = "$installed" ]
unchanged start
network true 172.16.0.1 12 false
reload
[ "$(field '@.instances.instance1.command[8]')" = wan ]
network false 192.168.1.1 24 true
reload
expect_empty
for pair in 192.168.3.1/15 10.1.2.3/7 203.0.113.1/24 10.1.2.0/24 192.168.0.255/24 172.16.0.1/31; do
    network true "${pair%/*}" "${pair#*/}" true
    reload
    expect_empty
done
network true 10.1.2.1 24 true
/etc/rc.d/S95idrug-home boot
unchanged boot
[ "$(field '@.instances.instance1.command[2]')" = 10.1.2.1/24 ]
echo fixture > "$dir/plan.json"
if [ -e /fixture.apk ]; then
    apk del --no-network idrug-home
    ! grep -q '^P:idrug-home$' /lib/apk/db/installed
else
    pkg remove idrug-home
fi
unchanged removal
[ "$(jsonfilter -i /tmp/removed -e '@.name')" = idrug-home ]
[ ! -L /etc/rc.d/S95idrug-home ]
[ ! -L /etc/rc.d/K10idrug-home ]
[ ! -e /usr/bin/idrug-home ]
[ ! -e "$init" ]
[ ! -e "$dir/owner.sha256" ]
[ "$(cat "$dir/plan.json")" = fixture ]
echo 'PASS: UCI and init hashes, startup links preserved, only idrug-home procd calls'
echo 'PASS: package install, init, WAN fallback, LAN checks, boot, removal, plan retention'
GUEST

timeout 30 bwrap --unshare-all --unshare-net --die-with-parent --clearenv \
    --setenv PATH /bin:/usr/bin:/sbin:/usr/sbin --bind "$work/guest" / \
    --dev /dev --proc /proc --tmpfs /tmp "${extra[@]}" --ro-bind "$pkg" "/fixture.$format" \
    --ro-bind "$work/ubus" /bin/ubus --ro-bind "$work/test" /test \
    /bin/sh /test
