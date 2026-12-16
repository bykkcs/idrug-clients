#!/usr/bin/env bash
set -euo pipefail

source_dir=${1:?Pass the path to a fresh ZedSecure checkout}
revision=772b316ff876c460e0141322c93242155976b4f5
bridge_dir=$(cd -- "$(dirname -- "$0")" && pwd)

git -C "$source_dir" checkout --detach "$revision"
desktop="$source_dir/desktop/src/main/kotlin/dev/cluvex/zedsecure/desktop"
cp "$bridge_dir/IdrugBackend.kt" "$desktop/IdrugBackend.kt"
if ! rg -q 'runIdrugBackend\(\)' "$desktop/Gui.kt"; then
    sed -i '/^fun main(args: Array<String>) {/a\    if (args.firstOrNull() == "--idrug-backend") { runIdrugBackend(); return }' "$desktop/Gui.kt"
fi
rg -q 'runIdrugBackend\(\)' "$desktop/Gui.kt"
helper="$desktop/core/WindowsHelper.kt"
if ! rg -q 'zedsecure-hev-timing\.log' "$helper"; then
    python3 "$bridge_dir/instrument-windows-helper.py" "$helper"
fi
