#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
hev=ui/src/main/jni/hev-socks5-tunnel
out=$(mktemp -d /tmp/idrug-hev-reassociate.XXXXXX)
flags=()
if [[ $# != 0 ]]; then flags+=("-DIDRUG_UDP_SOURCE=\"$(realpath -e "$1")\""); fi
cc -O1 -g -Wall -Werror -Wno-unused-parameter -fsanitize=address,undefined \
 -fno-omit-frame-pointer -ffunction-sections -fdata-sections -Wl,--gc-sections \
 -I"$hev/src" -I"$hev/src/misc" -I"$hev/src/core/include" \
 -I"$hev/third-part/hev-task-system/include" -I"$hev/third-part/lwip/src/include" \
 -I"$hev/third-part/lwip/src/ports/include" "${flags[@]}" \
 ui/src/test/native/hev_udp_reassociate_test.c "$hev/src/misc/hev-list.c" -o "$out/test"
"$out/test"
