engine=/etc/idrug-home/engine-linux-arm64.tar.gz
engine_sha=f13ce6083fe43ffbbc748a41f29d5fbc3e5cab58ce515934768b49bb0f85c570
idrug_archive() {
    [ ! -L "$1" ] && [ -f "$1" ] &&
        [ "$(ls -ldn "$1" | awk '{print $1 ":" $3}')" = -rw-------:0 ] &&
        [ "$(wc -c <"$1")" -eq 16208711 ] &&
        [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$engine_sha" ]
}
idrug_has_engine() {
    idrug_archive "$engine" && return 0
    [ -x /usr/bin/sing-box ] && printf '%s\n' '{"outbounds":[{"type":"vless","server":"192.0.2.1","server_port":443,"uuid":"00000000-0000-4000-8000-000000000001","tls":{"enabled":true,"server_name":"example.org"},"transport":{"type":"xhttp","host":"example.org","path":"/connect/community/","mode":"auto","x_padding_bytes":"100-1000"}}]}' |
        /usr/bin/sing-box check -c stdin >/dev/null 2>&1
}
