#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /tmp/idrug-hev-handshake.XXXXXX)
hev_dir=ui/src/main/jni/hev-socks5-tunnel
cc -std=gnu11 -g -O1 -Wall -Wextra -Werror -Wno-unused-parameter \
    -Wno-sign-compare -ffunction-sections -fdata-sections -Wl,--gc-sections \
    -fsanitize=address,undefined -fno-omit-frame-pointer \
    -I"$hev_dir/src/core/src" -I"$hev_dir/src/core/include" \
    -I"$hev_dir/third-part/hev-task-system/include" \
    ui/src/test/native/hev_handshake_failure_test.c -o "$test_dir/handshake"
for scenario in "${@:-0 1 2 3}"; do
    for mode in $scenario; do "$test_dir/handshake" "$mode"; done
done
