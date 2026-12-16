#!/usr/bin/env bash
# Run in WSL from apps/windows. Self-contained loopback lab. No system networking changes.
set -euo pipefail
umask 077
if [ "$#" -ne 2 ];then echo 'Use reproduce-udp.sh scenario WINDOWS_BUILD_DIR' >&2; exit 2; fi
scenario=$1
export IDRUG_TEST_BUILD="$2" IDRUG_TEST_XRAY_SHA="$(python3 -c 'import json;print(json.load(open("resources/windows-cores.json"))["xray"]["sha256"])')"
case "$scenario" in loss-only|restart-core|silence) ;; *) echo "Use loss-only, restart-core, or silence" >&2; exit 2;; esac
test -f engine-build/zeltun/src/udp/mod.rs
test -x tools/mingw-link.sh
test -f tools/stability/udp/origin.go
here=$(cd "$(dirname "$0")" && pwd)
scratch=$(mktemp -d /dev/shm/idrug-qa.XXXXXXXX)
cleanup_idrug_lab() {
 if [[ "$scratch" =~ ^/dev/shm/idrug-qa\.[[:alnum:]]{8}$ && -d "$scratch" && ! -L "$scratch" && -O "$scratch" ]];then
  find "$scratch" -xdev -depth -delete
 fi
}
trap cleanup_idrug_lab EXIT
export TMPDIR="$scratch"
export CARGO_TARGET_DIR="${IDRUG_AUDIT_TARGET_DIR:-$scratch/target}" GOCACHE="${GOCACHE:-$scratch/go-cache}"
export PATH="$PWD/toolchains/mingw/usr/bin:$PATH"
export CARGO_TARGET_X86_64_PC_WINDOWS_GNU_LINKER="$PWD/tools/mingw-link.sh"
export CC_x86_64_pc_windows_gnu="$PWD/toolchains/mingw/usr/bin/x86_64-w64-mingw32-gcc-win32"
export AR_x86_64_pc_windows_gnu="$PWD/toolchains/mingw/usr/bin/x86_64-w64-mingw32-ar"
export CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0 CARGO_INCREMENTAL=0 CARGO_BUILD_JOBS=2
mkdir -p "$scratch/lab"
cp Cargo.lock "$scratch/lab/"
cat > "$scratch/lab/Cargo.toml" <<TOML
[package]
name="udp-lab"
edition="2021"
version="0.1.0"
[[bin]]
name="udp-lab"
path="$here/udp_lab.rs"
[dependencies]
zeltun={path="$PWD/engine-build/zeltun"}
tokio={version="1",features=["full"]}
socket2="0.5"
windows-sys={version="0.59",features=["Win32_Networking_WinSock","Win32_Foundation"]}
serde_json="1"
TOML
cargo build --manifest-path "$scratch/lab/Cargo.toml" --target x86_64-pc-windows-gnu --offline >&2
cp "$CARGO_TARGET_DIR/x86_64-pc-windows-gnu/debug/udp-lab.exe" "$scratch/"
origin=tools/stability/udp/origin.go
GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -o "$scratch/origin.exe" "$origin"
export IDRUG_AUDIT_SCENARIO="$scenario" IDRUG_AUDIT_BIN="$(wslpath -w "$scratch")"
export WSLENV="IDRUG_TEST_BUILD:IDRUG_TEST_XRAY_SHA:IDRUG_AUDIT_SCENARIO:IDRUG_AUDIT_BIN${WSLENV:+:$WSLENV}"
powershell.exe -NoProfile -NonInteractive -Command "$(sed '1s/^\xEF\xBB\xBF//' "$here/Run-Udp.ps1")" | tr -d '\r'
