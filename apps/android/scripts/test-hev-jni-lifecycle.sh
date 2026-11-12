#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /tmp/idrug-hev-jni.XXXXXX)
jdk_dir=${JAVA_HOME:-/usr/lib/jvm/java-21-openjdk-amd64}
# OpenJDK uses void** for AttachCurrentThread; Android's jni.h uses JNIEnv**.
cc -std=gnu11 -g -O1 -pthread -Wall -Wextra -Werror -Wno-unused-parameter \
    -Wno-incompatible-pointer-types -fsanitize=address,undefined -fno-omit-frame-pointer \
    -I"$jdk_dir/include" -I"$jdk_dir/include/linux" \
    ui/src/test/native/hev_jni_lifecycle_test.c -o "$test_dir/lifecycle"
"$test_dir/lifecycle"
