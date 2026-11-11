#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /tmp/idrug-hev-udp-pin.XXXXXX)
hev_dir=ui/src/main/jni/hev-socks5-tunnel
"${CC:-cc}" -std=gnu11 -g -O1 -Wall -Wextra -Werror -Wno-unused-parameter \
    -Wno-sign-compare -ffunction-sections -fdata-sections -Wl,--gc-sections \
    -fsanitize=address,undefined -fno-omit-frame-pointer \
    -I"$hev_dir/src/core/src" -I"$hev_dir/src/core/include" \
    -I"$hev_dir/third-part/hev-task-system/include" \
    ui/src/test/native/hev_udp_source_pin_test.c -o "$test_dir/udp-pin"
"$test_dir/udp-pin"
printf 'Artifacts: %s\n' "$test_dir"
