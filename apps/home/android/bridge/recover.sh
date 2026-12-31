#!/bin/sh
# Read-only recovery after the phone lost the installation response.
# Accept only a digest over stdin; never echo either verifier or the key.
export PATH=/bin:/usr/bin:/sbin:/usr/sbin LC_ALL=C
exec 2>/dev/null
dir=/etc/idrug-home
owner=$dir/owner.sha256
tls=$dir/local-tls.pem
[ ! -L "$dir" ] && [ -f "$owner" ] && [ ! -L "$owner" ] || exit 13
[ "$(wc -c <"$owner")" -eq 65 ] && [ "$(wc -l <"$owner")" -eq 1 ] || exit 13
IFS= read -r expected || exit 13
[ "$(tr 'A-F' 'a-f' <"$owner")" = "$expected" ] || exit 13
[ -f "$tls" ] && [ ! -L "$tls" ] && [ "$(wc -c <"$tls")" -le 16384 ] || exit 14
# Buffer the first certificate until a complete PEM block is present.
awk '
    NR == 1 && $0 == "-----BEGIN CERTIFICATE-----" { start = 1; next }
    start && $0 == "-----END CERTIFICATE-----" && body {
        print "-----BEGIN CERTIFICATE-----\n" body $0
        complete = 1; exit
    }
    start && /^[A-Za-z0-9+\/=]+$/ { body = body $0 "\n"; next }
    { exit 14 }
    END { if (!complete) exit 14 }
' "$tls"
