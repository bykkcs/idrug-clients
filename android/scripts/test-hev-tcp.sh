#!/usr/bin/env bash
set -euo pipefail
project_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
test_build=$(mktemp -d /tmp/idrug-hev-tcp.XXXXXX)
trap 'rm -f "$test_build/hev-tcp-test"; rmdir "$test_build"' EXIT
hev="$project_root/ui/src/main/jni/hev-socks5-tunnel"
"${CC:-cc}" -O1 -g -Wall -Werror -Wno-unused-parameter \
    -fsanitize=address,undefined -fno-omit-frame-pointer \
    -ffunction-sections -fdata-sections -Wl,--gc-sections \
    -I "$hev/src" -I "$hev/src/misc" -I "$hev/src/core/include" \
    -I "$hev/third-part/hev-task-system/include" \
    -I "$hev/third-part/lwip/src/include" \
    -I "$hev/third-part/lwip/src/ports/include" \
    "$project_root/ui/src/test/native/hev_tcp_forwarding_test.c" \
    "$hev/src/misc/hev-ring-buffer.c" -o "$test_build/hev-tcp-test"
"$test_build/hev-tcp-test"
