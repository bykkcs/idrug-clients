#!/usr/bin/env bash
set -euo pipefail
idrug_rust_root=$(cd -- "$(dirname -- "$0")/.." && pwd)
export PATH="$idrug_rust_root/toolchains/mingw/usr/bin:$PATH"
export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER="$idrug_rust_root/tools/mingw-link.sh"
export CC_x86_64_pc_windows_gnu="$idrug_rust_root/toolchains/mingw/usr/bin/x86_64-w64-mingw32-gcc-win32"
export AR_x86_64_pc_windows_gnu="$idrug_rust_root/toolchains/mingw/usr/bin/x86_64-w64-mingw32-ar"
exec cargo build --manifest-path "$idrug_rust_root/Cargo.toml" --locked --target-dir "${CARGO_TARGET_DIR:-$idrug_rust_root/target-core}" --target x86_64-pc-windows-gnu -p idrug-runtime "$@"
