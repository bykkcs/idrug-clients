/* Run the real JNI lifecycle with a deterministic packet worker and JVM shim. */
#define ANDROID 1
#include <assert.h>
#include <stdarg.h>
#include <unistd.h>
#include "../../main/jni/hev-socks5-tunnel/src/hev-jni.c"

static atomic_int quit_requested, release_worker, ignore_quit, callback_count;
static atomic_long callback_generation;
static atomic_int callback_result;
static JNIEnv test_env;

int hev_socks5_tunnel_main(const char *path, int fd) {
    assert(fd == 42 && strcmp(path, "test-config") == 0);
    while (!atomic_load(&release_worker) &&
           (atomic_load(&ignore_quit) || !atomic_load(&quit_requested))) usleep(1000);
    return atomic_load(&ignore_quit) ? -1 : 0;
}
void hev_socks5_tunnel_quit(void) { atomic_store(&quit_requested, 1); }
void hev_socks5_tunnel_stats(size_t *a, size_t *b, size_t *c, size_t *d) { *a=*b=*c=*d=0; }
static const char *get_string(JNIEnv *env, jstring s, jboolean *copy) { return "test-config"; }
static void release_string(JNIEnv *env, jstring s, const char *text) {}
static jboolean no_exception(JNIEnv *env) { return JNI_FALSE; }
static void callback(JNIEnv *env, jclass c, jmethodID m, ...) {
    va_list ap; va_start(ap,m);
    atomic_store(&callback_generation,va_arg(ap,jlong));
    atomic_store(&callback_result,va_arg(ap,jint));
    atomic_fetch_add(&callback_count,1);
    va_end(ap);
}
static jint attach(JavaVM *vm, void **env, void *args) { *env=&test_env; return JNI_OK; }
static jint detach(JavaVM *vm) { return JNI_OK; }
static void reset_worker(void) {
    atomic_store(&quit_requested,0); atomic_store(&release_worker,0);
    atomic_store(&ignore_quit,0);
}

int main(void) {
    static const struct JNINativeInterface_ functions={
        .GetStringUTFChars=get_string, .ReleaseStringUTFChars=release_string,
        .CallStaticVoidMethod=callback, .ExceptionCheck=no_exception,
    };
    static const struct JNIInvokeInterface_ vm_functions={.AttachCurrentThread=attach,.DetachCurrentThread=detach};
    static JavaVM vm=&vm_functions;
    test_env=&functions; java_vm=&vm;
    pthread_mutex_init(&mutex,NULL);
    pthread_condattr_t attr; pthread_condattr_init(&attr);
    pthread_condattr_setclock(&attr,CLOCK_MONOTONIC);
    pthread_cond_init(&worker_finished,&attr); pthread_condattr_destroy(&attr);
    for (jlong token=1;token<=25;token++) {
        reset_worker();
        assert(native_start_service(&test_env,NULL,NULL,42,token));
        assert(!native_start_service(&test_env,NULL,NULL,42,999));
        assert(native_stop_service(&test_env,NULL));
        assert(!native_is_running(&test_env,NULL));
        assert(atomic_load(&callback_generation)==token);
        assert(atomic_load(&callback_result)==0);
        assert(native_stop_service(&test_env,NULL));
        assert(!thread_joinable);
    }
    assert(atomic_load(&callback_count)==25);
    puts("PASS 25 worker generations, duplicate start rejected, idempotent stop, exact callback owner");
    reset_worker(); atomic_store(&ignore_quit,1);
    assert(native_start_service(&test_env,NULL,NULL,42,26));
    assert(!native_stop_service(&test_env,NULL)); /* real five-second deadline */
    assert(thread_joinable && !worker_exited);
    assert(!native_start_service(&test_env,NULL,NULL,42,27));
    atomic_store(&release_worker,1);
    assert(native_stop_service(&test_env,NULL));
    assert(atomic_load(&callback_generation)==26 && atomic_load(&callback_result)==-1);
    assert(atomic_load(&callback_count)==26);
    puts("PASS shutdown deadline retains ownership; late worker exit releases it exactly once");
    reset_worker(); atomic_store(&release_worker,1); atomic_store(&ignore_quit,1);
    assert(native_start_service(&test_env,NULL,NULL,42,27));
    assert(native_stop_service(&test_env,NULL));
    assert(atomic_load(&callback_generation)==27 && atomic_load(&callback_result)==-1);
    puts("PASS unexpected worker exit is reported with native error code");
    return 0;
}
