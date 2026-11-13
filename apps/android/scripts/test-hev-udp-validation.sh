#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /tmp/idrug-hev-udp-validation.XXXXXX)
hev_dir=ui/src/main/jni/hev-socks5-tunnel
# Compile the exact production parser; unrelated static interface tables would
# otherwise retain every scheduler callback in an ASAN-instrumented include.
python3 - "$hev_dir/src/core/src/hev-socks5-udp.c" "$test_dir/udp-parser-under-test.inc" <<'PYEXTRACT'
from pathlib import Path
import sys
s = Path(sys.argv[1]).read_text()
start = s.index("static int\nhev_socks5_udp_recvmmsg_udp (")
end = s.index("\nint\nhev_socks5_udp_recvmmsg (", start)
Path(sys.argv[2]).write_text(s[start:end])
PYEXTRACT
"${CC:-cc}" -std=gnu11 -g -O1 -Wall -Wextra -Werror -Wno-unused-parameter \
    -Wno-sign-compare -ffunction-sections -fdata-sections -Wl,--gc-sections \
    -fsanitize=address,undefined -fno-omit-frame-pointer \
    -I"$test_dir" -I"$hev_dir/src/core/src" -I"$hev_dir/src/core/include" \
    -I"$hev_dir/third-part/hev-task-system/include" \
    ui/src/test/native/hev_udp_packet_validation_test.c -o "$test_dir/udp-validation"
"$test_dir/udp-validation"
printf 'Artifacts: %s\n' "$test_dir"
