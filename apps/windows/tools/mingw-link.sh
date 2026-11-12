#!/usr/bin/env bash
set -euo pipefail
idrug_rust_root=$(cd -- "$(dirname -- "$0")/.." && pwd)
exec "$idrug_rust_root/toolchains/mingw/usr/bin/x86_64-w64-mingw32-gcc-win32" "$@"
