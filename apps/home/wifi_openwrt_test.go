package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// Set IDRUG_WIFI_ROOTFS to extracted stock OpenWrt x86_64 roots separated by ':'.
// The guest has no network; only a synthetic LAN and fake APs, using real libuci.
func TestWifiOpenWrt(t *testing.T) {
	paths := os.Getenv("IDRUG_WIFI_ROOTFS")
	if paths == "" {
		t.Skip("requires IDRUG_WIFI_ROOTFS")
	}
	for _, root := range filepath.SplitList(paths) {
		t.Run(filepath.Base(root), func(t *testing.T) {
			t.Parallel()
			dir := t.TempDir()
			write := func(file, content string) {
				t.Helper()
				if err := os.WriteFile(filepath.Join(dir, file), []byte(content), 0755); err != nil {
					t.Fatal(err)
				}
			}
			write("ubus", wifiUbusStub)
			write("hostapd", "#!/bin/sh\n[ \"$1\" = -vsae ]\n")
			write("wifi.sh", strings.NewReplacer("window=120", "window=7", "PATH=/bin:", "PATH=/tmp/lab:/bin:").Replace(wifiProgram))
			write("check.sh", wifiLab)
			release, err := os.ReadFile(filepath.Join(root, "etc/openwrt_release"))
			if err != nil {
				t.Fatal(err)
			}
			write("release", strings.Replace(string(release), "DISTRIB_ARCH='x86_64'", "DISTRIB_ARCH='aarch64_cortex-a53'", 1))
			cmd := exec.Command("bwrap", "--unshare-all", "--uid", "0", "--gid", "0", "--die-with-parent", "--ro-bind", root, "/",
				"--tmpfs", "/tmp", "--tmpfs", "/etc/config", "--dev", "/dev", "--proc", "/proc",
				"--ro-bind", dir, "/tmp/lab", "--ro-bind", filepath.Join(dir, "release"), "/etc/openwrt_release",
				"--ro-bind", filepath.Join(dir, "ubus"), "/bin/ubus", "/bin/sh", "/tmp/lab/check.sh")
			out, err := cmd.CombinedOutput()
			if err != nil {
				t.Fatalf("%v: %s", err, out)
			}
		})
	}
}

const wifiUbusStub = `#!/bin/sh
[ "$1" != -t ] || shift 2
case "$*" in
    "call network reload")
        uci -q get wireless.reversed0.channel >/tmp/channel || :
        uci get wireless.main.ssid >/tmp/live24 || exit 1
        uci get wireless.other.ssid >/tmp/live5 || exit 1
        uci -q get wireless.main.key >/tmp/key24 || :
        uci -q get wireless.other.key >/tmp/key5 || :
        ;;
    "call network.wireless status")
        . /usr/share/libubox/jshn.sh
        json_init
        radio() {
            json_add_object "$1"
            json_add_boolean up 1
            json_add_boolean pending 0
            json_add_array interfaces
            json_add_object ""
            json_add_string section "$2"
            if [ -e /tmp/caps ]; then json_add_string ifname "test-$2"; fi
            json_add_object config
            json_add_string ssid "$(cat "$3")"
            json_close_object
            json_close_object
            json_close_array
            json_close_object
        }
        radio reversed1 main /tmp/live24
        radio reversed0 other /tmp/live5
        json_dump
        ;;

    "call iwinfo info "*)
        case "$*" in
            *test-main*) echo '{"country":"RU","channel":1,"htmode":"HT20","txpower":10,"htmodes":["HT20","HE20","HE40"]}' ;;
            *test-other*) printf '{"country":"RU","channel":%s,"htmode":"HE80","txpower":20,"htmodes":["HE20","HE80"]}\n' "$(cat /tmp/channel)" ;;
            *) exit 1 ;;
        esac ;;
    "call iwinfo freqlist "*)
        echo '{"results":[{"channel":1,"mhz":2412,"band":2,"restricted":false},{"channel":36,"mhz":5180,"band":5,"restricted":false},{"channel":40,"mhz":5200,"band":5,"restricted":false}]}' ;;
    "call iwinfo txpowerlist "*)
        echo '{"results":[{"dbm":1},{"dbm":10},{"dbm":20}]}' ;;
    *) exit 1 ;;
esac
`

const wifiLab = `#!/bin/sh
set -eu
trap 'echo "failed: $step"' EXIT
step=setup
chmod 755 /etc/config
mkdir /tmp/sysinfo
echo cudy,wr3000s-v1 > /tmp/sysinfo/board_name
umask 022
cat >/etc/config/wireless <<'WIRELESS'
config wifi-device 'reversed0'
 option band '5g'
config wifi-device 'reversed1'
 option band '2g'
config wifi-iface 'guest'
 option mode 'ap'
 option network 'guest'
 option device 'reversed1'
 option ssid 'Guest'
config wifi-iface 'main'
 option mode 'ap'
 option network 'lan'
 option device 'reversed1'
 option ssid 'old24'
 option encryption 'sae-mixed'
 option key 'fixture-only'
config wifi-iface 'other'
 option mode 'ap'
 option network 'lan'
 option device 'reversed0'
 option ssid 'old5'
 option encryption 'sae-mixed'
 option key 'fixture-only'
WIRELESS
echo "config interface 'lan'" >/etc/config/network
ubus call network reload
run() { printf '%s\n' "$@" | sh -c "$(cat /tmp/lab/wifi.sh)"; }
expect() {
    exp="$1"; shift
    got=$(run "$@")
    if [ "$got" != "$exp" ]; then echo "expected $exp";exit 1;fi
}
token=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
step=inspect
info=$(run info)
[ "$(echo "$info" | wc -l)" = 10 ]
rev=$(echo "$info" | tail -n1)
[ "$(echo "$info" | head -n9 | tr '\n' ' ')" = "1 1 1 1 1 6f6c643234 6f6c6435 sae-mixed sae-mixed " ]
step=stale
expect STALE apply "$token" "$token" A B '' ''
uci set wireless.guest.ssid=Pending
expect STALE apply "$rev" "$token" A B '' ''
[ "$(uci get wireless.guest.ssid)" = Pending ]
uci revert wireless
step=conflict
expect SECURITY apply "$rev" "$token" Shared Shared fixture-1 fixture-2
step=permissions
chmod 0666 /tmp/.uci/wireless
[ "$(run info | sed -n 3p)" = 0 ]
chmod 0644 /tmp/.uci/wireless
step=rollback
cp /etc/config/wireless /tmp/original
expect OK apply "$rev" "$token" Shared Shared fixture-1 fixture-1
sleep 3
cmp /etc/config/wireless /tmp/original
[ "$(cat /tmp/live24)" = Shared ] && [ "$(cat /tmp/live5)" = Shared ] || exit 1
[ "$(cat /tmp/key24)" = fixture-1 ]
[ "$(ls -ldn /tmp/.uci/wireless | awk '{print $1}')" = "-rw-------" ]
[ "$(uci get wireless.main.key)" = fixture-only ]
expect EXPIRED confirm wrong
expect BUSY apply "$rev" other A B '' ''
sleep 5
[ "$(cat /tmp/live24)" = old24 ] && [ "$(cat /tmp/live5)" = old5 ] || exit 1
[ "$(cat /tmp/key24)" = fixture-only ]
cmp /etc/config/wireless /tmp/original
expect EXPIRED confirm "$token"
step=confirm
secret="A '\$(touch /tmp/injected)' \\ # ;"
ssid="Дом '\$(touch /tmp/injected)'"
expect OK apply "$rev" "$token" "$ssid" office "$secret" ''
sleep 3
[ ! -e /tmp/injected ]
[ "$(cat /tmp/live5)" = office ]
[ "$(cat /tmp/key24)" = "$secret" ]
echo notready > /tmp/live5
expect WAIT confirm "$token"
echo office > /tmp/live5
expect OK confirm "$token"
expect EXPIRED confirm "$token"
[ "$(ls -ldn /etc/config/wireless | awk '{print $1}')" = "-rw-------" ]
[ "$(uci get wireless.other.ssid)" = office ]
[ "$(uci get wireless.main.ssid)" = "$ssid" ]
[ "$(uci get wireless.guest.ssid)" = Guest ]
[ "$(uci get wireless.main.key)" = "$secret" ]
[ "$(uci get wireless.other.key)" = fixture-only ]
step=security
rev=$(run info | tail -n1)
expect SECURITY apply "$rev" "$token" Same Same '' ''
uci set wireless.other.encryption=none
uci commit wireless
rev=$(run info | tail -n1)
expect UNSUPPORTED apply "$rev" "$token" A B '' fixture-pass
step=external
expect OK apply "$rev" "$token" New24 New5 another-fixture ''
sleep 3
uci set wireless.guest.ssid=External
uci commit wireless
expect STALE confirm "$token"
sleep 5
[ "$(uci get wireless.guest.ssid)" = External ]
[ "$(ls -ldn /etc/config/wireless | awk '{print $1}')" = "-rw-------" ]
[ "$(uci get wireless.other.ssid)" = office ]
[ "$(cat /tmp/live5)" = office ]
[ "$(cat /tmp/key24)" = "$secret" ]
step=psk-mixed
uci set wireless.main.encryption=psk-mixed
uci set wireless.other.encryption=psk-mixed
uci set wireless.other.key=fixture-only
uci commit wireless
info=$(run info)
[ "$(echo "$info" | head -n5 | tr '\n' ' ')" = "1 1 1 1 1 " ]
[ "$(echo "$info" | sed -n '8,9p' | tr '\n' ' ')" = "psk-mixed psk-mixed " ]
rev=$(echo "$info" | tail -n1)
expect SECURITY apply "$rev" "$token" Same Same different-one different-two
expect OK apply "$rev" "$token" "$ssid" office new-fixture-24 new-fixture-5
sleep 3
[ "$(cat /tmp/key24)" = new-fixture-24 ]
[ "$(cat /tmp/key5)" = new-fixture-5 ]
[ "$(uci get wireless.main.key)" = "$secret" ]
expect OK confirm "$token"
[ "$(uci get wireless.main.encryption)" = psk-mixed ]
[ "$(uci get wireless.other.encryption)" = psk-mixed ]
[ "$(uci get wireless.main.key)" = new-fixture-24 ]
[ "$(uci get wireless.other.key)" = new-fixture-5 ]
[ "$(uci get wireless.main.ssid)" = "$ssid" ]
[ "$(uci get wireless.other.ssid)" = office ]
step=radios
touch /tmp/caps
uci set wireless.reversed0.channel=36
uci set wireless.reversed0.htmode=HE80
uci set wireless.reversed0.txpower=20
uci set wireless.reversed1.channel=auto
uci set wireless.reversed1.htmode=HT20
uci set wireless.reversed1.txpower=10
uci commit wireless
ubus call network reload
info=$(run info)
[ "$(echo "$info" | wc -l)" = 14 ]
[ "$(echo "$info" | sed -n 11p)" = "auto|HT20|10|0|0|RU|1|HT20|10|HT20 HE20 HE40 |1 10 20 |1" ]
[ "$(echo "$info" | sed -n 13p)" = "36|HE80|20|0|0|RU|36|HE80|20|HE20 HE80 |1 10 20 |1" ]
rev=$(echo "$info" | sed -n 10p)
step=radio-rollback
cp /etc/config/wireless /tmp/original
expect OK apply "$rev" "$token" "$ssid" office '' '' '' '' '' '' '' '' 40 HE20 10 '' '' ''
sleep 3
[ "$(cat /tmp/channel)" = 40 ]
[ "$(uci get wireless.reversed0.channel)" = 36 ]
sleep 5
[ "$(cat /tmp/channel)" = 36 ]
cmp /etc/config/wireless /tmp/original
step=radio-confirm
expect OK apply "$rev" "$token" "$ssid" office 'fixture-new' '' 1 HE20 auto 1 1 sae-mixed 40 HE20 10 '' '' ''
sleep 3
[ "$(cat /tmp/channel)" = 40 ]
echo 36 >/tmp/channel
expect WAIT confirm "$token"
echo 40 >/tmp/channel
expect OK confirm "$token"
[ "$(uci get wireless.reversed0.channel)" = 40 ]
[ "$(uci get wireless.reversed0.htmode)" = HE20 ]
[ "$(uci get wireless.reversed0.txpower)" = 10 ]
[ "$(uci get wireless.reversed1.channel)" = 1 ]
[ "$(uci get wireless.reversed1.htmode)" = HE20 ]
[ -z "$(uci -q get wireless.reversed1.txpower)" ]
[ "$(uci get wireless.main.encryption)" = sae-mixed ]
[ "$(uci get wireless.main.ieee80211w)" = 1 ]
[ "$(uci get wireless.main.hidden)" = 1 ]
[ "$(uci get wireless.main.isolate)" = 1 ]
[ "$(uci get wireless.guest.ssid)" = External ]
rm /tmp/caps
step=ambiguous
uci set wireless.guest.network=lan
uci commit wireless
[ "$(run info | sed -n 3p)" = 0 ]
expect BUSY apply "$(run info | tail -n1)" "$token" Z Y '' ''
step=board
echo unsupported >/tmp/sysinfo/board_name
if run info;then exit 1;fi
trap - EXIT
`
