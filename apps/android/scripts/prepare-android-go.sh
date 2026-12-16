#!/usr/bin/env bash
set -euo pipefail

# A private toolchain: never patch the user's Go installation or module cache.
# The supported app ABI is arm64-v8a. The host compiler keeps its normal clock.
project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
version=${1:?Usage: prepare-android-go.sh goVERSION}
[[ "$version" =~ ^go1\.[0-9]+\.[0-9]+$ ]] || exit 2
prepared="$project_dir/ui/build/android-go-boottime/$version"
patch_file="$project_dir/scripts/go-runtime/android-arm64-boottime.patch"
mkdir -p "$project_dir/ui/build/android-go-boottime"
exec 8>"$prepared.lock"
flock 8
if [[ ! -f "$prepared/.idrug-boottime" || "$patch_file" -nt "$prepared/.idrug-boottime" ]]; then
    source_root=$(GOTOOLCHAIN="$version" go env GOROOT)
    mkdir -p "$prepared"
    chmod -R u+w "$prepared"
    cp -a "$source_root/." "$prepared/"
    chmod u+w "$prepared"
    chmod -R u+w "$prepared/src/runtime"
    patch --batch --forward -p1 -d "$prepared" < "$patch_file" >&2
    touch "$prepared/.idrug-boottime"
fi
test "$(GOROOT="$prepared" GOTOOLCHAIN=local "$prepared/bin/go" env GOVERSION)" = "$version"
grep -Eq '^#define CLOCK_BOOTTIME 7$' "$prepared/src/runtime/sys_linux_arm64.s"
grep -Eq 'MOVW.*\$CLOCK_BOOTTIME, R0' "$prepared/src/runtime/sys_linux_arm64.s"
printf '%s\n' "$prepared"
