#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /tmp/idrug-hev-read.XXXXXX)
hev_dir=ui/src/main/jni/hev-socks5-tunnel
includes=("-I$hev_dir/src" "-I$hev_dir/src/misc" "-I$hev_dir/src/core/include"
          "-I$hev_dir/third-part/hev-task-system/include"
          "-I$hev_dir/third-part/lwip/src/include"
          "-I$hev_dir/third-part/lwip/src/ports/include")
flags=(-std=gnu11 -g -O1 -Wall -Wextra -Werror -Wno-unused-parameter
       -Wno-sign-compare -Wno-unused-result -ffunction-sections -fdata-sections
       -fsanitize=address,undefined -fno-omit-frame-pointer)
"${CC:-cc}" "${flags[@]}" "${includes[@]}" -Wl,--gc-sections \
    ui/src/test/native/hev_read_failure_regression.c \
    "$hev_dir/src/misc/hev-list.c" \
    "$hev_dir/src/core/src/hev-socks5-misc.c" -o "$test_dir/hev-read-regression"
"$test_dir/hev-read-regression" "$@"
printf 'Artifacts: %s\n' "$test_dir"
