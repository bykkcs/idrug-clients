#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /tmp/idrug-hev-stop.XXXXXX)
hev_dir=ui/src/main/jni/hev-socks5-tunnel
cc -std=gnu11 -g -O1 -Wall -Wextra -Werror -Wno-unused-parameter \
 -Wno-sign-compare -Wno-unused-result -ffunction-sections -fdata-sections \
 -fsanitize=address,undefined -fno-omit-frame-pointer -Wl,--gc-sections \
 -I"$hev_dir/src" -I"$hev_dir/src/misc" -I"$hev_dir/src/core/include" \
 -I"$hev_dir/third-part/hev-task-system/include" \
 -I"$hev_dir/third-part/lwip/src/include" -I"$hev_dir/third-part/lwip/src/ports/include" \
 ui/src/test/native/hev_stop_signal_test.c -o "$test_dir/stop"
"$test_dir/stop"
