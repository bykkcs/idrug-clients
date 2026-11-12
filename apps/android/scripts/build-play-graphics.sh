#!/usr/bin/env bash
set -euo pipefail

# Rebuild the unchanged native implementation used by graphics-path 1.1.0.
# Its official AAR has 16-KB LOADs but a 4-KB-only RELRO end. Never binary-patch ELF.
project_dir=$(cd "$(dirname "$0")/.." && pwd)
build_dir="$project_dir/ui/build/play-graphics"
source_commit=794e3806700833665f48f56f7dd3581642a6057f
source_base="https://raw.githubusercontent.com/androidx/androidx/$source_commit/graphics/graphics-path/src/main/cpp"
mkdir -p "$build_dir/source/math" "$build_dir/native/jni/arm64-v8a"
exec 9>"$build_dir/build.lock"
flock 9

for source_file in Conic.cpp Conic.h Path.h PathIterator.cpp PathIterator.h pathway.cpp scalar.h libandroidx.graphics.path.map math/TVecHelpers.h math/compiler.h math/vec2.h; do
    if [[ ! -f "$build_dir/source/$source_file" ]]; then
        curl --fail --location --silent --show-error --retry 3 \
            "$source_base/$source_file" -o "$build_dir/source/$source_file.part"
        mv "$build_dir/source/$source_file.part" "$build_dir/source/$source_file"
    fi
done

if [[ ! -f "$build_dir/upstream.aar" ]]; then
    curl --fail --location --silent --show-error --retry 3 \
        https://dl.google.com/dl/android/maven2/androidx/graphics/graphics-path/1.1.0/graphics-path-1.1.0.aar \
        -o "$build_dir/upstream.aar.part"
    mv "$build_dir/upstream.aar.part" "$build_dir/upstream.aar"
fi
printf '%s  %s\n' d031370d45ba4129a175fe9de913328a512b01a3c267e0eaf6b9b759f35842ae "$build_dir/upstream.aar" | sha256sum --check --status

sdk_dir=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$(sed -n 's/^sdk.dir=//p' "$project_dir/local.properties")}}
ndk_dir=${ANDROID_NDK_HOME:-$sdk_dir/ndk/28.2.13676358}
compiler="$ndk_dir/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android24-clang++"
"$compiler" -std=c++17 -O2 -fPIC -fvisibility=hidden -fstack-protector-strong \
    -ffunction-sections -fdata-sections -D_FORTIFY_SOURCE=2 -shared -static-libstdc++ \
    "$build_dir/source/Conic.cpp" "$build_dir/source/PathIterator.cpp" "$build_dir/source/pathway.cpp" \
    -Wl,--version-script="$build_dir/source/libandroidx.graphics.path.map" \
    -Wl,-soname,libandroidx.graphics.path.so -Wl,--gc-sections \
    -Wl,-z,max-page-size=16384,-z,common-page-size=16384,-z,relro,-z,now \
    -o "$build_dir/native/jni/arm64-v8a/libandroidx.graphics.path.so"

# Preserve the official Java classes, metadata and Apache license, replace only native code.
cp "$build_dir/upstream.aar" "$build_dir/graphics-path-1.1.0-play-next.aar"
(cd "$build_dir/native" && zip -q "$build_dir/graphics-path-1.1.0-play-next.aar" jni/arm64-v8a/libandroidx.graphics.path.so)
mv "$build_dir/graphics-path-1.1.0-play-next.aar" "$build_dir/graphics-path-1.1.0-play.aar"
