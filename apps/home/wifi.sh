#!/bin/sh
# Embedded as a constant by wifi.go. Only data is read from stdin.
export PATH=/bin:/usr/bin:/sbin:/usr/sbin LC_ALL=C
umask 077
exec 2>/dev/null
state=/tmp/idrug-home.wifi
delta=/tmp/.uci/wireless
window=120

reply() { printf '%s\n' "$1"; exit 0; }
now() { cut -d. -f1 /proc/uptime; }
hex() { printf '%s' "$1" | hexdump -v -e '1/1 "%02x"'; printf '\n'; }
get() { uci -q get "wireless.$1"; }
revision() {
    # Never export even an unsalted hash of a password-bearing config.
    local hashes
    hashes=$(sha256sum /proc/sys/kernel/random/boot_id /etc/config/wireless /etc/config/network) || return 1
    printf '%s' "$hashes" | sha256sum | cut -d' ' -f1
}
# Only ordinary root-owned, singly linked files in the trusted config directories.
safe_file() {
    [ ! -L "$1" ] && [ -f "$1" ] &&
        ls -ldn "$1" | awk '$1 ~ /^-rw-[-r]--[-r]--$/ && $2 == 1 && $3 == 0 {ok=1} END {exit !ok}'
}
private_file() {
    safe_file "$1" && { [ "$(ls -ldn "$1" | awk '{print $1}')" = "-rw-------" ] || chmod 600 "$1"; }
}
clean() {
    local f
    for f in /tmp/.uci/wireless /tmp/.uci/network; do
        [ ! -L "$f" ] && { [ ! -e "$f" ] || { [ -f "$f" ] && [ ! -s "$f" ]; }; } || return 1
    done
    { [ ! -e "$delta" ] || safe_file "$delta"; } &&
        safe_file /etc/config/network && safe_file /etc/config/wireless &&
        [ ! -L /etc/config ] && [ ! -e /var/run/uci/wireless ] && [ ! -e /var/run/uci/network ] &&
        ls -ldn /etc/config |
            awk '$3 == 0 && $1 ~ /^drwx.[-]..[-].$/ {ok=1} END {exit !ok}' &&
        [ ! -L /tmp/.uci ] && { [ ! -e /tmp/.uci ] ||
            ls -ldn /tmp/.uci | awk '$3 == 0 && $1 ~ /^drwx.[-]..[-].$/ { ok = 1 } END { exit !ok }'; }
}
live() {
    local radio="$1" section="$2" name="$3" data
    data=$(ubus -t 3 call network.wireless status | jsonfilter \
        -e "@[\"$radio\"].up" -e "@[\"$radio\"].pending" \
        -e "@[\"$radio\"].interfaces[@.section=\"$section\"].config.ssid") || return 1
    [ "$data" = "true
false
$name" ]
}
online() {
    live "$radio24" "$ap24" "$1" && live "$radio5" "$ap5" "$2"
}

# Match by band + mode + LAN, never by radio index or order. Guest, mesh,
# client and repeater sections must not be used as substitute LAN APs.
scan() {
    local i=0 ref ap radio ssid on
    ap24= ap5= name24= name5= on24=0 on5=0
    while [ "$(get "@wifi-iface[$i]")" = wifi-iface ]; do
        ref="@wifi-iface[$i]"
        i=$((i + 1))
        [ "$i" -le 32 ] || return 1
        [ "$(get "$ref.mode")" = ap ] || continue
        case " $(get "$ref.network") " in
            ' lan ') ;;
            *' lan '*) return 1 ;;
            *) continue ;;
        esac
        ap=$(uci -q -X show "wireless.$ref" | sed -n '1s/^wireless\.\([a-zA-Z0-9_]*\)=wifi-iface$/\1/p')
        radio=$(get "$ref.device")
        case "$radio" in ''|*[!a-zA-Z0-9_]*) return 1 ;; esac
        [ -n "$ap" ] && [ "$(get "$radio")" = wifi-device ] || return 1
        ssid=$(get "$ap.ssid") || return 1
        # Command substitution strips trailing newlines. Refuse a lossy read.
        [ "$(get "$ap.ssid" | wc -c)" -eq "$((${#ssid} + 1))" ] || return 1
        on=0
        case "$(get "$radio.disabled"):$(get "$ap.disabled")" in :|0:|:0|0:0) on=1 ;; esac
        case "$(get "$radio.band")" in
            2g) [ -z "$ap24" ] || return 1
                ap24=$ap radio24=$radio name24=$ssid on24=$on ;;
            5g) [ -z "$ap5" ] || return 1
                ap5=$ap radio5=$radio name5=$ssid on5=$on ;;
            *) return 1 ;;
        esac
    done
    [ "$on24:$on5" = 1:1 ] && [ -n "$name24" ] && [ -n "$name5" ] && [ "$radio24" != "$radio5" ]
}

# Use a private UCI delta in tmpfs. Show it to netifd only during its
# synchronous config read. The original flash config stays authoritative on
# reboot and another LuCI save cannot commit our proposal during the countdown.
reload_wifi() { ubus -t 5 call network reload >/dev/null; }
unchanged() { clean && [ "$(revision)" = "$rev" ]; }
discard() {
    rm -f "$state/token" "$state/revision" "$state/until" "$state/wireless" "$state/ready"
    rmdir "$state"
}
owns() { [ "$state" -ef /proc/self/fd/9 ] && [ "$(cat "$state/token")" = "$token" ]; }
rollback() {
    owns || return
    if ! reload_wifi; then sleep 2; reload_wifi; fi
    discard
}
watch() {
    # No HTTP request pipes survive in the monitor.
    # It inherits the directory lock, which it releases before waiting.
    trap '' HUP
    sleep 2
    owns || return
    unchanged || { discard; return; }
    # UCI leaves empty delta files behind. Keep their inodes and cooperate
    # with libuci's file locks instead of unlinking a concurrent writer.
    : >>"$delta" || { discard; return; }
    exec 8<"$delta" || { discard; return; }
    flock -n 8 && [ "$delta" -ef /proc/self/fd/8 ] && unchanged || { discard; return; }
    # A previous UCI invocation with umask 022 can leave a public empty file.
    private_file "$delta" || { discard; return; }
    cat "$state/wireless" >"$delta" || { : >"$delta"; discard; return; }
    flock -u 8
    local ok=0 remaining
    reload_wifi && ok=1
    if flock 8 && [ "$delta" -ef /proc/self/fd/8 ] && cmp -s "$delta" "$state/ready"; then
        : >"$delta" || ok=0
    else
        ok=0
    fi
    exec 8<&-
    [ "$ok" = 1 ] && unchanged || { rollback; return; }
    flock -u 9 || { rollback; return; }
    remaining=$((until - $(now)))
    [ "$remaining" -le 0 ] || sleep "$remaining"
    flock 9 && rollback
}

# Only ordinary personal keys are editable. A protection change also needs
# a new password, local SAE support and an explicit choice of security mode.
security() {
    local ap="$1" option
    encryption=$(get "$ap.encryption")
    capable=0
    case "$encryption" in
        psk-mixed|psk2|psk2+ccmp|psk2+aes|sae|sae+ccmp|sae-mixed|sae-mixed+ccmp)
            kind=${encryption%%+*}
            [ -n "$(get "$ap.key")" ] || return
            for option in sae_password wpa_psk_file wpa_psk_radius radius_server; do
                [ -z "$(get "$ap.$option")" ] || return
            done
            capable=1 ;;
        none|owe) kind=$encryption ;;
        *) kind=other ;;
    esac
}
protections() {
    security "$ap24"
    enc24=$encryption sec24=$kind can24=$capable
    security "$ap5"
    enc5=$encryption sec5=$kind can5=$capable
}

# The output only includes the whitelisted public radio capabilities.
# Device names are taken from the matched AP, not from HTTP input.
iw_device() {
    local radio="$1" ap="$2" ifname
    ifname=$(ubus -t 2 call network.wireless status |
        jsonfilter -e "@[\"$radio\"].interfaces[@.section=\"$ap\"].ifname") || return 1
    case "$ifname" in ''|*[!0-9a-zA-Z_.-]*) return 1 ;; esac
    printf '{"device":"%s"}' "$ifname"
}
radio_info() {
    local radio="$1" ap="$2" can="$3" query info freq modes powers ch mode power hidden isolate country livech livemode livepower sae=0
    [ -z "$(get "$radio.channels")$(get "$radio.freqlist")" ] || return 1
    query=$(iw_device "$radio" "$ap") || return 1
    info=$(ubus -t 2 call iwinfo info "$query") || return 1
    freq=$(ubus -t 2 call iwinfo freqlist "$query" | tr -d '\r\n\t ') || return 1
    modes=$(jsonfilter -s "$info" -e '@.htmodes[*]' | tr '\n' ' ')
    powers=$(ubus -t 2 call iwinfo txpowerlist "$query" | jsonfilter -e '@.results[*].dbm' | tr '\n' ' ')
    country=$(jsonfilter -s "$info" -e '@.country')
    livech=$(jsonfilter -s "$info" -e '@.channel')
    livemode=$(jsonfilter -s "$info" -e '@.htmode')
    livepower=$(jsonfilter -s "$info" -e '@.txpower')
    ch=$(get "$radio.channel")
    mode=$(get "$radio.htmode")
    power=$(get "$radio.txpower")
    hidden=$(get "$ap.hidden")
    isolate=$(get "$ap.isolate")
    case "$ch$mode$power$hidden$isolate$country$livech$livemode$livepower" in *[!0-9a-zA-Z]*) return 1 ;; esac
    [ -n "$freq" ] && [ -n "$mode" ] && [ -n "$modes" ] || return 1
    if [ "$can" = 1 ] && [ -z "$(get "$ap.ieee80211r")$(get "$ap.wps_pushbutton")$(get "$ap.sae_pwe")" ] &&
        hostapd -vsae >/dev/null 2>&1; then
        case "$(get "$ap.encryption")" in psk-mixed|psk2|sae|sae-mixed) sae=1 ;; esac
    fi
    printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n%s\n' "${ch:-auto}" "$mode" "${power:-auto}" "${hidden:-0}" \
        "${isolate:-0}" "$country" "$livech" "$livemode" "$livepower" "$modes" "$powers" "$sae" "$freq"
}
# Full dynamic validation happens in Go. Only allow specific scalar UCI fields here.
stage_radio() {
    local radio="$1" ap="$2" ch="$3" mode="$4" power="$5" hidden="$6" isolate="$7" security="$8" mfp
    case "$ch" in
        '') ;;
        auto|[1-9]|[1-9][0-9]|1[0-9][0-9]) stage "$radio.channel" "$ch" || return 1 ;;
        *) return 1 ;;
    esac
    case "$mode" in
        '') ;;
        HT20|HT40|VHT20|VHT40|VHT80|HE20|HE40|HE80) stage "$radio.htmode" "$mode" || return 1 ;;
        *) return 1 ;;
    esac
    case "$power" in
        '') ;;
        auto) uci -q -t "$state" delete "wireless.$radio.txpower" || return 1 ;;
        [1-9]|[12][0-9]|30) stage "$radio.txpower" "$power" || return 1 ;;
        *) return 1 ;;
    esac
    case "$hidden" in '') ;; 0|1) stage "$ap.hidden" "$hidden" || return 1 ;; *) return 1 ;; esac
    case "$isolate" in '') ;; 0|1) stage "$ap.isolate" "$isolate" || return 1 ;; *) return 1 ;; esac
    if [ -n "$security" ]; then
        case "$security" in psk2) mfp=0 ;; sae-mixed) mfp=1 ;; sae) mfp=2 ;; *) return 1 ;; esac
        hostapd -vsae >/dev/null 2>&1 && stage "$ap.encryption" "$security" && stage "$ap.ieee80211w" "$mfp" || return 1
    fi
    return 0
}
staged() { uci -q -t "$state" get "wireless.$1"; }
actual_channel() {
    local radio="$1" ap="$2" ch query
    ch=$(staged "$radio.channel")
    [ "$ch" != "$(get "$radio.channel")" ] || return 0
    [ "$ch" != auto ] || return 0
    query=$(iw_device "$radio" "$ap") || return 1
    [ "$(ubus -t 2 call iwinfo info "$query" | jsonfilter -e '@.channel')" = "$ch" ]
}

info() {
    local rev editable=0 a b
    rev=$(revision) || exit 1
    if scan && [ ! -e "$state" ] && clean &&
        online "$name24" "$name5" && [ "$(revision)" = "$rev" ]; then editable=1; fi
    protections
    printf '%s\n' "$on24" "$on5" "$editable" "$can24" "$can5"
    hex "$name24"
    hex "$name5"
    printf '%s\n' "$sec24" "$sec5" "$rev"
    if [ "$editable" = 1 ]; then
        a=$(radio_info "$radio24" "$ap24" "$can24") || a="-
-"
        b=$(radio_info "$radio5" "$ap5" "$can5") || b="-
-"
        if [ "$a" != "$b" ] && [ "$(revision)" = "$rev" ]; then
            printf '%s\n%s\n' "$a" "$b"
        fi
    fi
}

# UCI batch uses single quotes with backslash escaping outside of quotes.
# printf and [ are ash builtins; the value never reaches an external argv.
stage() {
    local ref="$1" value="$2" escaped
    escaped=$(printf '%s' "$value" | sed "s/'/'\\\\''/g") || return 1
    printf "set wireless.%s='%s'\n" "$ref" "$escaped" |
        uci -q -t "$state" batch >/dev/null &&
        [ "$(uci -q -t "$state" get "wireless.$ref")" = "$value" ]
}

apply() {
    local rev="$1" token="$2" until ssid24="$3" ssid5="$4" pass24="$5" pass5="$6"
    unchanged || reply STALE
    [ ! -e "$state" ] && scan && online "$name24" "$name5" || reply BUSY
    protections
    [ -z "$pass24" ] || [ "$can24" = 1 ] || reply UNSUPPORTED
    [ -z "$pass5" ] || [ "$can5" = 1 ] || reply UNSUPPORTED
    [ -z "$security24" ] || [ -n "$pass24" ] || reply UNSUPPORTED
    [ -z "$security5" ] || [ -n "$pass5" ] || reply UNSUPPORTED
    [ -n "$extended" ] || [ "$ssid24" != "$name24" ] || [ "$ssid5" != "$name5" ] ||
        { [ -n "$pass24" ] && [ "$pass24" != "$(get "$ap24.key")" ]; } ||
        { [ -n "$pass5" ] && [ "$pass5" != "$(get "$ap5.key")" ]; } || reply STALE
    mkdir -m 700 "$state" || reply BUSY
    trap discard EXIT
    exec 9<"$state" || exit 1
    flock -n 9 && unchanged || reply STALE
    [ -d /tmp/.uci ] || mkdir -m 700 /tmp/.uci || reply BUSY
    until=$(($(now) + window))
    printf '%s\n' "$rev" >"$state/revision" &&
        printf '%s\n' "$token" >"$state/token" &&
        printf '%s\n' "$until" >"$state/until" &&
        stage "$ap24.ssid" "$ssid24" && stage "$ap5.ssid" "$ssid5" &&
        { [ -z "$pass24" ] || stage "$ap24.key" "$pass24"; } &&
        { [ -z "$pass5" ] || stage "$ap5.key" "$pass5"; } &&
        stage_radio "$radio24" "$ap24" "$channel24" "$mode24" "$power24" "$hidden24" "$isolate24" "$security24" &&
        stage_radio "$radio5" "$ap5" "$channel5" "$mode5" "$power5" "$hidden5" "$isolate5" "$security5" || reply BUSY
    if [ "$ssid24" = "$ssid5" ]; then
        [ "$(staged "$ap24.encryption")" = "$(staged "$ap5.encryption")" ] || reply SECURITY
        local first_mfp second_mfp
        first_mfp=$(staged "$ap24.ieee80211w")
        second_mfp=$(staged "$ap5.ieee80211w")
        case "$(staged "$ap24.encryption")" in sae) default=2 ;; sae-mixed) default=1 ;; *) default=0 ;; esac
        [ "${first_mfp:-$default}" = "${second_mfp:-$default}" ] || reply SECURITY
        case "$sec24" in
            none|owe) ;;
            *) [ "$can24:$can5" = 1:1 ] &&
                [ "$(staged "$ap24.key")" = "$(staged "$ap5.key")" ] || reply SECURITY ;;
        esac
    fi
    cp "$state/wireless" "$state/ready" && unchanged || reply BUSY
    trap '' HUP
    ( exec </dev/null >/dev/null 2>&1; watch ) &
    trap - EXIT
    reply OK
}
confirm() {
    local token="$1" rev ssid24 ssid5
    [ ! -L "$state" ] && [ "$(ls -ldn "$state" | awk '{print $1 ":" $3}')" = drwx------:0 ] || reply EXPIRED
    exec 9<"$state" || exit 1
    flock -n 9 || reply WAIT
    owns && [ "$(now)" -lt "$(cat "$state/until")" ] || reply EXPIRED
    rev=$(cat "$state/revision")
    unchanged && scan && cmp -s "$state/wireless" "$state/ready" || reply STALE
    ssid24=$(uci -q -t "$state" get "wireless.$ap24.ssid") &&
        ssid5=$(uci -q -t "$state" get "wireless.$ap5.ssid") || reply STALE
    online "$ssid24" "$ssid5" && actual_channel "$radio24" "$ap24" && actual_channel "$radio5" "$ap5" || reply WAIT
    unchanged && [ "$(now)" -lt "$(cat "$state/until")" ] || reply EXPIRED
    local key24 key5
    key24=$(uci -q -t "$state" get "wireless.$ap24.key")
    key5=$(uci -q -t "$state" get "wireless.$ap5.key")
    private_file /etc/config/wireless && unchanged &&
        [ "$(now)" -lt "$(cat "$state/until")" ] || reply STALE
    uci -q -t "$state" commit wireless || reply EXPIRED
    [ "$(get "$ap24.ssid")" = "$ssid24" ] && [ "$(get "$ap5.ssid")" = "$ssid5" ] &&
        [ "$(get "$ap24.key")" = "$key24" ] && [ "$(get "$ap5.key")" = "$key5" ] || reply EXPIRED
    discard
    reply OK
}

[ "$(id -u)" = 0 ] || exit 1
case "$(cat /tmp/sysinfo/board_name)" in
    cudy,wr3000s-v1|cudy,wr3000s-v1-ubootmod) ;;
    *) exit 1 ;;
esac
grep -qx "DISTRIB_ARCH='aarch64_cortex-a53'" /etc/openwrt_release &&
    grep -Eq "^DISTRIB_RELEASE='(24\.10|25\.12)\.[0-9]+'$" /etc/openwrt_release || exit 1
IFS= read -r op || exit 1
case "$op" in
    info) info ;;
    apply)
        IFS= read -r rev && IFS= read -r token &&
            IFS= read -r ssid24 && IFS= read -r ssid5 &&
            IFS= read -r pass24 && IFS= read -r pass5 || exit 1
        extended=
        if IFS= read -r channel24; then
            IFS= read -r mode24 && IFS= read -r power24 && IFS= read -r hidden24 &&
                IFS= read -r isolate24 && IFS= read -r security24 && IFS= read -r channel5 &&
                IFS= read -r mode5 && IFS= read -r power5 && IFS= read -r hidden5 &&
                IFS= read -r isolate5 && IFS= read -r security5 || exit 1
            extended=1
        fi
        apply "$rev" "$token" "$ssid24" "$ssid5" "$pass24" "$pass5" ;;
    confirm) IFS= read -r token && confirm "$token" ;;
    *) exit 1 ;;
esac
