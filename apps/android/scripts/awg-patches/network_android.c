#include <jni.h>
#include <pthread.h>

struct go_string { const char *str; long n; };
extern int awgRefreshNetwork(int handle, struct go_string endpoints);
static JavaVM *vm;
static jclass bridge;
static jmethodID protect_method;
static pthread_mutex_t callback_lock = PTHREAD_MUTEX_INITIALIZER;

JNIEXPORT jboolean JNICALL
Java_pw_idrug_connections_vpn_AwgNetworkBridge_initialize0(JNIEnv *env, jclass klass) {
    pthread_mutex_lock(&callback_lock);
    if (!bridge) {
        (*env)->GetJavaVM(env, &vm);
        bridge = (*env)->NewGlobalRef(env, klass);
        protect_method = (*env)->GetStaticMethodID(env, klass, "protectFd", "(I)Z");
    }
    int ready = vm && bridge && protect_method;
    pthread_mutex_unlock(&callback_lock);
    return ready ? JNI_TRUE : JNI_FALSE;
}

int idrug_awg_protect_fd(int fd) {
    JNIEnv *env = NULL;
    pthread_mutex_lock(&callback_lock);
    JavaVM *owner = vm;
    jclass cls = bridge;
    jmethodID method = protect_method;
    pthread_mutex_unlock(&callback_lock);
    if (!owner || !cls || !method) return 0;
    int attached = 0;
    if ((*owner)->GetEnv(owner, (void **)&env, JNI_VERSION_1_6) != JNI_OK) {
        if ((*owner)->AttachCurrentThread(owner, &env, NULL) != JNI_OK) return 0;
        attached = 1;
    }
    jboolean ok = (*env)->CallStaticBooleanMethod(env, cls, method, (jint)fd);
    if ((*env)->ExceptionCheck(env)) { (*env)->ExceptionClear(env); ok = JNI_FALSE; }
    if (attached) (*owner)->DetachCurrentThread(owner);
    return ok == JNI_TRUE;
}

JNIEXPORT jint JNICALL
Java_pw_idrug_connections_vpn_AwgNetworkBridge_refresh0(JNIEnv *env, jclass cls,
                                                       jint handle, jstring endpoints) {
    const char *text = (*env)->GetStringUTFChars(env, endpoints, NULL);
    if (!text) return -3;
    int result = awgRefreshNetwork(handle, (struct go_string){text, (*env)->GetStringUTFLength(env, endpoints)});
    (*env)->ReleaseStringUTFChars(env, endpoints, text);
    return result;
}
