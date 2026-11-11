#include <android/multinetwork.h>
#include <jni.h>

JNIEXPORT jboolean JNICALL
Java_pw_idrug_connections_engine_NativeBridge_nativeBindSocket(
    JNIEnv *env, jclass type, jlong network_handle, jint fd)
{
    (void)env;
    (void)type;
    if (network_handle == 0 || fd < 0)
        return JNI_FALSE;
    /* Does not take fd ownership. Android Network handles are opaque uint64s. */
    return android_setsocknetwork((net_handle_t)network_handle, fd) == 0
               ? JNI_TRUE : JNI_FALSE;
}
