LOCAL_PATH := $(call my-dir)
IDRUG_JNI_PATH := $(LOCAL_PATH)

# HEV is the only packet-path implementation in production. It consumes the
# Android TUN descriptor and forwards TCP/UDP to Xray's loopback SOCKS inbound.
include $(LOCAL_PATH)/hev-socks5-tunnel/Android.mk

# Keep YAML import and Android socket binding in a small JNI library.
# None of the former lwIP/REALITY transport implementation is linked.
include $(CLEAR_VARS)
LOCAL_PATH := $(IDRUG_JNI_PATH)
LOCAL_MODULE := idrug
LOCAL_SRC_FILES := \
    yaml_jni_bridge.c \
    network_jni_bridge.c \
    libyaml/src/api.c \
    libyaml/src/dumper.c \
    libyaml/src/emitter.c \
    libyaml/src/loader.c \
    libyaml/src/parser.c \
    libyaml/src/reader.c \
    libyaml/src/scanner.c \
    libyaml/src/writer.c
LOCAL_C_INCLUDES := \
    $(LOCAL_PATH)/libyaml/include \
    $(LOCAL_PATH)/compat \
    $(LOCAL_PATH)
LOCAL_CFLAGS := \
    -std=c11 \
    -DYAML_DECLARE_STATIC \
    -DHAVE_CONFIG_H \
    -D_FORTIFY_SOURCE=2 \
    -fstack-protector-strong \
    -fvisibility=hidden \
    -ffunction-sections \
    -fdata-sections \
    -Wall \
    -Wformat \
    -Wformat-security \
    -Werror=format-security \
    -Wno-unused-variable \
    -Wno-unused-function \
    -O2
LOCAL_LDFLAGS := \
    -Wl,--version-script=$(LOCAL_PATH)/exports.map \
    -Wl,-z,max-page-size=16384 \
    -Wl,-z,common-page-size=16384 \
    -Wl,-z,relro \
    -Wl,-z,now \
    -Wl,--as-needed \
    -Wl,--gc-sections
LOCAL_LDLIBS := -llog -landroid
include $(BUILD_SHARED_LIBRARY)
