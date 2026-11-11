#!/usr/bin/env bash
set -euo pipefail
project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
# Use the pinned upstream module/dependencies prepared by the production build.
source_dir="$project_dir/ui/build/awg-boottime/amneziawg-android-5c16489e2cd9ed3a0a7a27c7445bba5238132f86/tunnel/tools/libwg-go"
cd "$source_dir"
GOTOOLCHAIN=go1.25.0 go test -race -timeout 60s \
    "$project_dir/scripts/awg-patches/protected_bind.go" \
    "$project_dir/scripts/awg-patches/network_refresh.go" \
    "$project_dir/scripts/awg-patches/network_refresh_test.go"
