#!/bin/sh
# Runs inside the installer's private, temporary staging directory.
# 20: no package operation, 21: old installation restored, 22: verify manually.
exec 2>/dev/null
export PATH=/bin:/usr/bin:/sbin:/usr/sbin LC_ALL=C
trap '' HUP PIPE
umask 077
dir=/etc/idrug-home
init=/etc/init.d/idrug-home
agent=/usr/bin/idrug-home
meta=/usr/lib/opkg/info/idrug-home
work=$(pwd -P) || exit 20
new=0.18.0-1

regular() { [ ! -L "$1" ] && [ -f "$1" ] && [ -s "$1" ]; }
sha() { sha256sum "$1" | cut -d' ' -f1; }
installed_version() {
    opkg list-installed idrug-home | awk '
        $1=="idrug-home" && $2=="-" { release=$3 }
        END { if (NR==1 && release) print release }'
}
version() { [ "$(installed_version)" = "$1" ]; }
state() {
    for name in owner.sha256 local-tls.pem plan.json pilot-device pilot-vless.json home-enabled; do
        file="$dir/$name"
        [ ! -L "$file" ] || return 1
        if [ -e "$file" ]; then regular "$file" && sha256sum "$file" || return 1; fi
    done
}
healthy() {
    version "$1" && regular "$agent" && regular "$init" &&
        [ "$(sha "$agent")" = "$2" ] && [ "$(sha "$init")" = "$3" ] &&
        "$init" enabled && "$init" running && idrug_has_engine &&
        state >after && cmp -s before after
}
# Build a rollback package from the installed program and its own hooks.
# No owner, TLS private key, connection profile or engine enters an IPK.
backup() {
    mkdir previous hooks &&
        regular "$meta.control" && regular "$meta.postinst" && regular "$meta.prerm" &&
        cp -p "$meta.control" hooks/control && cp -p "$meta.postinst" hooks/postinst &&
        cp -p "$meta.prerm" hooks/prerm &&
        grep -qx 'Package: idrug-home' hooks/control && grep -Fqx "Version: $old" hooks/control &&
        grep -qx 'Architecture: aarch64_cortex-a53' hooks/control &&
        tar -czf previous/control.tar.gz -C hooks ./control ./postinst ./prerm &&
        tar -czf previous/data.tar.gz -C / ./usr/bin/idrug-home ./etc/init.d/idrug-home &&
        printf '2.0\n' >previous/debian-binary &&
        tar -czf rollback.ipk -C previous ./debian-binary ./data.tar.gz ./control.tar.gz &&
        [ "$(member_sha rollback.ipk ./usr/bin/idrug-home)" = "$old_agent" ] &&
        [ "$(member_sha rollback.ipk ./etc/init.d/idrug-home)" = "$old_init" ]
}
member_sha() {
    tar -xzOf "$1" ./data.tar.gz | tar -xzOf - "$2" | sha256sum | cut -d' ' -f1
}
preflight() {
    [ "$(id -u)" = 0 ] && [ "$(dirname "$work")" = /tmp ] &&
        [ "$(ls -ldn . | awk '{print $1 ":" $3}')" = drwx------:0 ] &&
        [ ! -L "$dir" ] && [ -d "$dir" ] && regular "$dir/owner.sha256" &&
        regular "$dir/local-tls.pem" && regular "$agent" && regular "$init" &&
        regular "$meta.list" && regular home.ipk || return 1
    exec 9<"$dir"
    flock -n 9 || return 1
    old=$(installed_version)
    case "$old" in 0.13.0-1|0.14.0-1|0.14.1-1|0.14.2-1|0.16.0-1|0.16.1-1|0.17.0-1) ;; *) return 1 ;; esac
    "$init" enabled && "$init" running &&
        idrug_has_engine && [ "$(sha home.ipk)" = "$expected" ] &&
        [ "$(tr 'A-F' 'a-f' <"$dir/owner.sha256")" = "$owner" ] &&
        [ "$(wc -c <"$dir/owner.sha256")" = 65 ] || return 1
    # A legacy, individually provisioned package might own the verifier.
    # Upgrading it could remove that file. Only generic installs are eligible.
    if grep -Eq 'etc/idrug-home/.+' "$meta.list"; then return 1; fi
    state >before || return 1
    old_agent=$(sha "$agent")
    old_init=$(sha "$init")
    new_agent=$(member_sha home.ipk ./usr/bin/idrug-home)
    new_init=$(member_sha home.ipk ./etc/init.d/idrug-home)
    empty=$(printf '' | sha256sum | cut -d' ' -f1)
    [ "${#new_agent}" = 64 ] && [ "${#new_init}" = 64 ] &&
        [ "$new_init" != "$empty" ] && [ "$new_agent" != "$empty" ] &&
        tar -xzOf home.ipk ./control.tar.gz | tar -xzOf - ./control >control &&
        grep -qx 'Package: idrug-home' control && grep -Fqx "Version: $new" control &&
        grep -qx 'Architecture: aarch64_cortex-a53' control &&
        tar -xzOf home.ipk ./data.tar.gz | tar -tzf - >members &&
        ! grep -Eq 'etc/idrug-home/.+' members && backup
}
restore() {
    # Never restore unrelated opkg metadata or overwrite a user's settings.
    if ! version "$old" || [ "$(sha "$agent")" != "$old_agent" ] || [ "$(sha "$init")" != "$old_init" ]; then
        opkg --force-downgrade install "$work/rollback.ipk" || return 1
    fi
    "$init" enabled || "$init" enable || return 1
    "$init" running || "$init" start || return 1
    healthy "$old" "$old_agent" "$old_init"
}
IFS= read -r owner && IFS= read -r expected || exit 20
preflight >/dev/null || exit 20
umask 022
# A dropped SSH connection or a phone that cannot reach the new HTTPS
# listener must not leave the unconfirmed version running.
if opkg install "$work/home.ipk" >/dev/null &&
    healthy "$new" "$new_agent" "$new_init" >/dev/null &&
    printf 'READY\n' && IFS= read -r -t 25 answer && [ "$answer" = confirm ] &&
    healthy "$new" "$new_agent" "$new_init" >/dev/null; then
    exit 0
fi
restore >/dev/null && exit 21
exit 22
