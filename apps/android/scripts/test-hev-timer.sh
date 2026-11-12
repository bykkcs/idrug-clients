#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /tmp/idrug-hev-timer.XXXXXX)
hev_dir=ui/src/main/jni/hev-socks5-tunnel
includes=("-I$hev_dir/src" "-I$hev_dir/src/misc" "-I$hev_dir/src/core/include"
          "-I$hev_dir/third-part/hev-task-system/include"
          "-I$hev_dir/third-part/lwip/src/include"
          "-I$hev_dir/third-part/lwip/src/ports/include")
# The included legacy translation units have pre-existing sign comparisons and
# unused callback arguments/results. Keep all other extra warnings fatal.
flags=(-std=gnu11 -g -O1 -Wall -Wextra -Werror -Wno-unused-parameter
       -Wno-sign-compare -Wno-unused-result -ffunction-sections -fdata-sections
       -fsanitize=address,undefined -fno-omit-frame-pointer)
"${CC:-cc}" "${flags[@]}" "${includes[@]}" -Wl,--gc-sections \
    ui/src/test/native/hev_timer_regression.c \
    "$hev_dir/src/misc/hev-list.c" \
    "$hev_dir/src/core/src/hev-socks5-misc.c" -o "$test_dir/hev-timer-regression"
"$test_dir/hev-timer-regression"
"${CC:-cc}" "${flags[@]}" "${includes[@]}" -fsyntax-only \
    "$hev_dir/src/hev-socks5-tunnel.c" \
    "$hev_dir/third-part/lwip/src/core/ipv4/ip4_frag.c" \
    "$hev_dir/third-part/lwip/src/core/ipv6/ip6_frag.c"
printf 'PASS affected timer and reassembly translation units compile; artifacts: %s\n' "$test_dir"
