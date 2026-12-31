#!/bin/sh
# sh -c SCRIPT idrug-install MANAGER INSTALL_LUCI EXPECT_OWNER [WITH_ENGINE]
# The SSH client owns cleanup of the private upload directory.
export PATH=/bin:/usr/bin:/sbin:/usr/sbin LC_ALL=C
dir=/etc/idrug-home
owner=$dir/owner.sha256
tls=$dir/local-tls.pem
init=/etc/init.d/idrug-home
regular() { [ -f "$1" ] && [ ! -L "$1" ] && [ -s "$1" ]; }
digest() {
    regular "$1" && [ "$(wc -c <"$1")" -eq 65 ] &&
        [ "$(wc -l <"$1")" -eq 1 ] && grep -Eq '^[0-9A-Fa-f]{64}$' "$1"
}
listening() {
    netstat -ltn | awk '$4 ~ /:9443$/ { found = 1 } END { exit !found }'
}
package_state() {
    # No output on a missing/unreadable database. Do not treat it as empty.
    if [ "$manager" = apk ]; then
        awk '/^P:idrug-home$/ { found = 1 } END { print found ? 1 : 0 }' /lib/apk/db/installed
    else
        awk '/^Package:/ { ours = ($2 == "idrug-home") }
             ours && /^Status:/ && $NF == "installed" { found = 1 }
             END { print found ? 1 : 0 }' /usr/lib/opkg/status
    fi
}
same_claim() {
    [ ! -L "$dir" ] && regular "$owner" && regular "$claim" &&
        [ "$claim" -ef "$owner" ] && cmp -s owner.sha256 "$owner"
}
finish_claim() {
    # Only undo our own publication on a clean package failure. Partial
    # installations must retain the verifier, even if post-install failed.
    if [ "$committed" = 0 ] && [ ! -e "$init" ] && [ ! -e /usr/bin/idrug-home ] &&
        [ "$(package_state)" = 0 ]; then
        same_claim && rm "$owner"
        if [ -n "$copy" ] && [ "$copy" -ef "$engine" ]; then rm "$engine"; fi
    fi
    [ -z "$copy" ] || rm "$copy"
    rm "$claim"
}

install_home() {
    copy=
    [ "$(id -u)" = 0 ] || exit 10
    case "$#:${4:-0}:$3" in 3:0:*|4:1:0) ;; *) exit 10 ;; esac
    case "$1" in apk|opkg) ;; *) exit 10 ;; esac
    case "$2:$3" in 0:0|0:1|1:0|1:1) ;; *) exit 10 ;; esac
    manager=$1
    command -v "$manager" >/dev/null && command -v flock >/dev/null || exit 10
    work=$(pwd -P) || exit 10
    [ "$(dirname "$work")" = /tmp ] &&
        [ "$(ls -ldn . | awk '{print $1 ":" $3}')" = drwx------:0 ] || exit 10
    # The client already committed the checked uploads. Allow the local
    # transaction to finish if Dropbear loses its connection.
    trap '' HUP
    [ -d "$dir" ] || mkdir -m 700 "$dir" || exit 13
    [ ! -L "$dir" ] && [ "$(ls -ldn "$dir" | awk '{print $1 ":" $3}')" = drwx------:0 ] || exit 13
    # Lock the persistent directory, not a removable file in /tmp. A second
    # phone may have checked this same router before we started.
    exec 9<"$dir"
    flock -n 9 || exit 10
    [ ! -L "$owner" ] && [ ! -L "$tls" ] || exit 13
    if [ "$3" = 0 ]; then
        [ ! -e "$owner" ] && digest owner.sha256 || exit 13
        [ "$(package_state)" = 0 ] && [ ! -e "$init" ] && [ ! -e /usr/bin/idrug-home ] || exit 10
        listening && exit 10
    else
        digest "$owner" || exit 13
        [ "$(package_state)" = 1 ] || exit 10
    fi
    if [ "$1" = apk ]; then
        regular home.apk && regular idrug-home.pem || exit 10
        keys=$(mktemp -d "$work/keys.XXXXXX") || exit 10
        cp idrug-home.pem "$keys/" || exit 10
        apk verify --keys-dir "$keys" "$work/home.apk" || exit 12
    else
        regular home.ipk || exit 10
    fi
    if [ "$4" = 1 ]; then
        [ ! -e "$engine" ] && [ ! -L "$engine" ] && idrug_archive engine-linux-arm64.tar.gz || exit 15
        idrug_has_engine && exit 10
        # Account for the uploads already on tmpfs.
        avail() { df -kP "$1" | awk 'NR == 2 {print $4}'; }
        extra=0
        if [ "$2" = 1 ] && [ ! -f /www/cgi-bin/luci ]; then extra=1; fi
        [ "$(avail /overlay)" -ge "$((30720 + extra * 4096))" ] &&
            [ "$(avail /tmp)" -ge "$((73728 + extra * 8192 - $(du -sk . | cut -f1)))" ] || exit 10
    fi
    if [ "$2" = 1 ] && [ ! -f /www/cgi-bin/luci ]; then
        "$1" update || exit 11
        if [ "$1" = apk ]; then
            apk add luci-ssl || exit 11
        else
            opkg install luci-ssl || exit 11
        fi
        [ -f /www/cgi-bin/luci ] || exit 11
    fi
    if [ "$3" = 0 ]; then
        # Both packages start the service from their post-install hook.
        # Publish exactly once, on the same filesystem, before either hook.
        committed=0
        claim=$(mktemp "$dir/.installing.XXXXXX") || exit 13
        trap finish_claim EXIT
        if [ "$4" = 1 ]; then
            [ "$(avail /overlay)" -ge 30720 ] || exit 10
            copy=$(mktemp "$dir/.engine.XXXXXX") &&
                cat engine-linux-arm64.tar.gz >"$copy" &&
                idrug_archive "$copy" && ln -T "$copy" "$engine" || exit 15
        fi
        cat owner.sha256 >"$claim" && digest "$claim" &&
            ln -T "$claim" "$owner" && same_claim || exit 13
    fi
    if [ "$1" = apk ]; then
        apk add --no-network --repositories-file /dev/null --keys-dir "$keys" \
            --cache-packages=no "$work/home.apk" || exit 12
    else
        opkg install "$work/home.ipk" || exit 12
    fi
    [ "$(package_state)" = 1 ] && [ -x "$init" ] && [ -x /usr/bin/idrug-home ] || exit 12
    committed=1
    [ ! -L "$dir" ] && digest "$owner" || exit 13
    [ "$3" = 1 ] || same_claim || exit 13
    "$init" enable || exit 14
    "$init" running || "$init" start || exit 14
    for attempt in 1 2 3 4 5 6 7 8 9 10; do
        if regular "$tls" && "$init" running && listening; then
            return 0
        fi
        sleep 1
    done
    exit 14
}

install_home "$@" >/dev/null
# Validate the complete block before printing anything, even for a truncated
# certificate immediately followed by private key material.
sed -n '/^-----BEGIN CERTIFICATE-----$/,/^-----END CERTIFICATE-----$/p' "$tls" |
    awk 'NR == 1 && $0 == "-----BEGIN CERTIFICATE-----" { begin = 1; next }
         $0 == "-----END CERTIFICATE-----" && !end { end = NR; next }
         /^[A-Za-z0-9+\/=]+$/ { body = body $0 "\n"; next }
         { bad = 1 }
         END {
             if (bad || !begin || !body || end != NR) exit 14
             print "-----BEGIN CERTIFICATE-----\n" body "-----END CERTIFICATE-----"
         }'
