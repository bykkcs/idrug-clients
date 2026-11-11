#include <jni.h>
#include <stdlib.h>
#include "_cgo_export.h"

static JavaVM *idrug_vm;
static jclass idrug_class;
static jmethodID idrug_protect;
static jmethodID idrug_log;

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void *reserved) {
    JNIEnv *env = NULL;
    if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK) return JNI_ERR;
    jclass local = (*env)->FindClass(env, "pw/idrug/connections/engine/mihomo/MihomoNative");
    if (!local) return JNI_ERR;
    idrug_class = (*env)->NewGlobalRef(env, local);
    (*env)->DeleteLocalRef(env, local);
    idrug_protect = (*env)->GetStaticMethodID(env, idrug_class, "protectFd", "(I)Z");
    if (!idrug_protect) return JNI_ERR;
    idrug_log = (*env)->GetStaticMethodID(env, idrug_class, "emitNativeLog", "(Ljava/lang/String;)V");
    if (!idrug_log) return JNI_ERR;
    idrug_vm = vm;
    return JNI_VERSION_1_6;
}

int idrug_protect_socket(int fd) {
    JNIEnv *env = NULL;
    int attached = 0;
    if (!idrug_vm) return 0;
    jint state = (*idrug_vm)->GetEnv(idrug_vm, (void **)&env, JNI_VERSION_1_6);
    if (state == JNI_EDETACHED) {
        if ((*idrug_vm)->AttachCurrentThread(idrug_vm, &env, NULL) != JNI_OK) return 0;
        attached = 1;
    } else if (state != JNI_OK) return 0;
    jboolean ok = (*env)->CallStaticBooleanMethod(env, idrug_class, idrug_protect, (jint)fd);
    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); ok = JNI_FALSE; }
    if (attached) (*idrug_vm)->DetachCurrentThread(idrug_vm);
    return ok == JNI_TRUE;
}

void idrug_log_message(const char *message) {
    JNIEnv *env = NULL;
    int attached = 0;
    if (!idrug_vm || !idrug_log) return;
    jint state = (*idrug_vm)->GetEnv(idrug_vm, (void **)&env, JNI_VERSION_1_6);
    if (state == JNI_EDETACHED) {
        if ((*idrug_vm)->AttachCurrentThread(idrug_vm, &env, NULL) != JNI_OK) return;
        attached = 1;
    } else if (state != JNI_OK) return;
    jstring line = (*env)->NewStringUTF(env, message);
    if (line) { (*env)->CallStaticVoidMethod(env, idrug_class, idrug_log, line); (*env)->DeleteLocalRef(env,line); }
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    if (attached) (*idrug_vm)->DetachCurrentThread(idrug_vm);
}

static jstring error_string(JNIEnv *env, char *error) {
    if (!error) return NULL;
    jstring result = (*env)->NewStringUTF(env, error);
    free(error);
    return result;
}

JNIEXPORT jstring JNICALL Java_pw_idrug_connections_engine_mihomo_MihomoNative_start0(JNIEnv *env, jobject self, jstring raw, jstring home) {
    const char *r = (*env)->GetStringUTFChars(env, raw, NULL);
    const char *h = (*env)->GetStringUTFChars(env, home, NULL);
    if (!r || !h) {
        if (r) (*env)->ReleaseStringUTFChars(env, raw, r);
        if (h) (*env)->ReleaseStringUTFChars(env, home, h);
        return NULL; // Pending JNI allocation exception is propagated to Kotlin.
    }
    char *error = idrug_start((char *)r, (char *)h);
    (*env)->ReleaseStringUTFChars(env, raw, r); (*env)->ReleaseStringUTFChars(env, home, h);
    return error_string(env, error);
}
JNIEXPORT jstring JNICALL Java_pw_idrug_connections_engine_mihomo_MihomoNative_stop0(JNIEnv *env, jobject self) {
    return error_string(env, idrug_stop());
}
JNIEXPORT jstring JNICALL Java_pw_idrug_connections_engine_mihomo_MihomoNative_validate0(JNIEnv *env, jobject self, jstring raw) {
    const char *r = (*env)->GetStringUTFChars(env, raw, NULL);
    if (!r) return NULL;
    char *error = idrug_validate((char *)r);
    (*env)->ReleaseStringUTFChars(env, raw, r);
    return error_string(env, error);
}
JNIEXPORT jlong JNICALL Java_pw_idrug_connections_engine_mihomo_MihomoNative_downloaded0(JNIEnv *env, jobject self) { return (jlong)idrug_downloaded(); }
JNIEXPORT jlong JNICALL Java_pw_idrug_connections_engine_mihomo_MihomoNative_uploaded0(JNIEnv *env, jobject self) { return (jlong)idrug_uploaded(); }
JNIEXPORT jlong JNICALL Java_pw_idrug_connections_engine_mihomo_MihomoNative_probe0(JNIEnv *env, jobject self, jstring proxy, jstring roots) {
    const char *p = (*env)->GetStringUTFChars(env, proxy, NULL);
    const char *r = (*env)->GetStringUTFChars(env, roots, NULL);
    if (!p || !r) {
        if (p) (*env)->ReleaseStringUTFChars(env, proxy, p);
        if (r) (*env)->ReleaseStringUTFChars(env, roots, r);
        return -1;
    }
    jlong result = (jlong)idrug_probe((char *)p, (char *)r);
    (*env)->ReleaseStringUTFChars(env, proxy, p); (*env)->ReleaseStringUTFChars(env, roots, r);
    return result;
}

JNIEXPORT void JNICALL Java_pw_idrug_connections_engine_mihomo_MihomoNative_physicalNetwork0(JNIEnv *env, jobject self, jboolean available) { idrug_physical_network(available == JNI_TRUE); }

JNIEXPORT jstring JNICALL Java_pw_idrug_connections_engine_mihomo_MihomoNative_pauseNetwork0(JNIEnv *env, jobject self) {
    return error_string(env, idrug_pause_network());
}
JNIEXPORT jstring JNICALL Java_pw_idrug_connections_engine_mihomo_MihomoNative_resumeNetwork0(JNIEnv *env, jobject self) {
    return error_string(env, idrug_resume_network());
}
