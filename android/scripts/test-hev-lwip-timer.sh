#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /tmp/idrug-hev-lwip.XXXXXX)
hev_dir=ui/src/main/jni/hev-socks5-tunnel
includes=("-I$hev_dir/src" "-I$hev_dir/src/misc" "-I$hev_dir/src/core/include"
          "-I$hev_dir/third-part/hev-task-system/include"
          "-I$hev_dir/third-part/lwip/src/include"
          "-I$hev_dir/third-part/lwip/src/ports/include")
flags=(-std=gnu11 -g -O1 -Wall -Wextra -Werror -Wno-unused-parameter
       -Wno-sign-compare -Wno-unused-result -ffunction-sections -fdata-sections
       -fsanitize=address,undefined -fno-omit-frame-pointer)
if [[ $# != 0 ]]; then
    [[ $# == 2 && $1 == --baseline ]] || { printf 'Usage: %s [--baseline ORIGINAL_TUNNEL_SOURCE]\n' "$0" >&2; exit 2; }
    baseline_source=$(realpath -e -- "$2")
    flags+=("-DIDRUG_TIMER_SOURCE=\"$baseline_source\"" -DIDRUG_TIMER_BASELINE=1)
fi
mapfile -t sources < <(rg --files "$hev_dir/third-part/lwip/src/core" -g '*.c' | sort)
"${CC:-cc}" "${flags[@]}" "${includes[@]}" -Wl,--gc-sections \
    ui/src/test/native/hev_lwip_timer_integration.c \
    "$hev_dir/third-part/lwip/src/ports/lib/mem.c" "${sources[@]}" \
    -o "$test_dir/hev-lwip-timer"
"$test_dir/hev-lwip-timer"
printf 'Artifacts: %s\n' "$test_dir"
