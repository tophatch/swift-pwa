// swiftpwa_android.c - JNI boundary implementation. See
// include/swiftpwa_android.h for the contract.
//
// Implementation notes:
//
//   - We cache the `JavaVM*` in `JNI_OnLoad`. Per-thread JNIEnv is
//     attached on demand via `AttachCurrentThread`; threads spawned
//     by Swift's cooperative pool are not initially JVM threads.
//
//   - The Kotlin side (`SwiftPWABridge`) holds the WebView + Handler.
//     We hold a global ref to the bridge object and call its
//     methods (`postToPage`, `loadUrl`, `evaluateJs`, `runOnMain`)
//     from Swift. The Java methods themselves do the
//     `runOnUiThread` hop using Android's `Handler`.
//
//   - The bridge is replaced while Swift is calling it: every
//     `onResume` attaches again, including the one right after launch.
//     So a call never uses the global ref itself, which could be
//     deleted under it (ART aborts the process for that). It takes a
//     local ref while holding the lock that replacing the global one
//     needs, and that keeps the object alive until the call is done.

#include "include/swiftpwa_android.h"

#include <stdlib.h>
#include <string.h>

// JNI is only meaningful on Android; on host platforms (compiled as
// part of `swift build` from a Mac/Linux/Windows dev box) the .c
// compiles to an empty TU so the package graph stays whole.
#ifdef __ANDROID__

#include <jni.h>
#include <android/log.h>
// `ALooper_addFd`: the UI thread's native loop, which `Looper.loop()` polls.
#include <android/looper.h>
#include <pthread.h>

#define LOG_TAG "swift-pwa"
#define LOGI(...) __android_log_print(ANDROID_LOG_INFO,  LOG_TAG, __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, LOG_TAG, __VA_ARGS__)

// ---------------------------------------------------------------------
// Global state. All globals are touched from JNI threads (binder
// pool) and from Swift's cooperative pool.
// ---------------------------------------------------------------------

static JavaVM *g_vm = NULL;

// Global ref to the Kotlin-side `SwiftPWABridge` instance. Set on
// `attach_bridge`, cleared on `detach_bridge`. Read, replaced and
// deleted only under `g_bridge_mu`; calls go through `begin_call`.
static jobject g_bridge_ref = NULL;
static pthread_mutex_t g_bridge_mu = PTHREAD_MUTEX_INITIALIZER;

// Cached method IDs on the bridge class. Populated lazily on first
// call from a JNI-attached thread.
static jmethodID g_mid_post_to_page    = NULL;
static jmethodID g_mid_load_url        = NULL;
static jmethodID g_mid_set_title       = NULL;
static jmethodID g_mid_set_fullscreen  = NULL;
static jmethodID g_mid_spawn_window    = NULL;
static jmethodID g_mid_evaluate_js     = NULL;
static jmethodID g_mid_open_devtools   = NULL;
static jmethodID g_mid_run_on_main     = NULL;
static jmethodID g_mid_rpc_call        = NULL;

// Inbound (Java -> Swift) callback registered by Swift.
static swiftpwa_android_inbound_fn g_inbound_fn = NULL;
static void *g_inbound_user = NULL;

// Quit (JNI -> Swift) callback registered by Swift.
static swiftpwa_android_quit_fn g_quit_fn = NULL;
static swiftpwa_android_navigation_fn g_navigation_fn = NULL;
static void *g_navigation_user = NULL;
static swiftpwa_android_mount_resolve_fn g_mount_resolve_fn = NULL;
static void *g_mount_resolve_user = NULL;
static void *g_quit_user = NULL;

// Main-thread runner registered by Swift.
static swiftpwa_android_main_fn g_main_fn = NULL;

// Host event channel (Kotlin -> Swift, no reply) registered by Swift.
static swiftpwa_android_host_event_fn g_host_event_fn = NULL;
static void *g_host_event_user = NULL;

// Small buffer for host events that arrive *before* Swift installs the
// handler. The handler is registered inside `swiftPwaMain` on a worker
// thread, but a launch intent (e.g. "Open with") is pushed from
// `MainActivity.onCreate` on the UI thread first — without buffering, that
// event is dropped and the file that launched the app never reaches JS.
// Guarded by a dedicated mutex, because dispatch and handler-install run on
// different threads.
// Capacity is tiny on purpose: launch delivers one event; overflow is
// dropped rather than grown unboundedly.
#define SWIFTPWA_HOST_EVENT_BUF_MAX 16
static char *g_host_event_pending[SWIFTPWA_HOST_EVENT_BUF_MAX];
static int g_host_event_pending_n = 0;
static pthread_mutex_t g_host_event_mu = PTHREAD_MUTEX_INITIALIZER;

// ---------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------

static JNIEnv *attach_env(int *did_attach) {
    *did_attach = 0;
    if (!g_vm) return NULL;
    JNIEnv *env = NULL;
    jint rc = (*g_vm)->GetEnv(g_vm, (void **)&env, JNI_VERSION_1_6);
    if (rc == JNI_EDETACHED) {
        if ((*g_vm)->AttachCurrentThread(g_vm, &env, NULL) == JNI_OK) {
            *did_attach = 1;
        } else {
            return NULL;
        }
    } else if (rc != JNI_OK) {
        return NULL;
    }
    return env;
}

static void detach_env(int did_attach) {
    if (did_attach && g_vm) {
        (*g_vm)->DetachCurrentThread(g_vm);
    }
}

/// Start a call into the bridge: this thread's env, and the bridge as a local
/// ref so that replacing the global one can't free it mid-call. NULL, with
/// nothing to undo, if no bridge is attached. A bridge is only ever set once
/// the method IDs are cached, so those need no check of their own.
static JNIEnv *begin_call(int *did_attach, jobject *bridge) {
    JNIEnv *env = attach_env(did_attach);
    if (!env) return NULL;
    pthread_mutex_lock(&g_bridge_mu);
    *bridge = g_bridge_ref ? (*env)->NewLocalRef(env, g_bridge_ref) : NULL;
    pthread_mutex_unlock(&g_bridge_mu);
    if (!*bridge) {
        detach_env(*did_attach);
        return NULL;
    }
    return env;
}

/// Finish a call `begin_call` started. The delete matters on a thread that was
/// attached already, which keeps its local refs until it returns to Java.
static void end_call(JNIEnv *env, int did_attach, jobject bridge) {
    (*env)->DeleteLocalRef(env, bridge);
    detach_env(did_attach);
}

/// Put `gref` (or NULL) in place of the current global ref and delete that one.
static void replace_bridge(JNIEnv *env, jobject gref) {
    pthread_mutex_lock(&g_bridge_mu);
    jobject prev = g_bridge_ref;
    g_bridge_ref = gref;
    if (prev) (*env)->DeleteGlobalRef(env, prev);
    pthread_mutex_unlock(&g_bridge_mu);
}

static int cache_method_ids(JNIEnv *env, jobject bridge) {
    jclass cls = (*env)->GetObjectClass(env, bridge);
    if (!cls) return 0;
    g_mid_post_to_page  = (*env)->GetMethodID(env, cls, "postToPage",  "(Ljava/lang/String;)V");
    g_mid_load_url      = (*env)->GetMethodID(env, cls, "loadUrl",     "(Ljava/lang/String;)V");
    g_mid_set_title     = (*env)->GetMethodID(env, cls, "setTitle",    "(Ljava/lang/String;)V");
    g_mid_set_fullscreen = (*env)->GetMethodID(env, cls, "setFullscreen", "(Z)V");
    g_mid_spawn_window  = (*env)->GetMethodID(env, cls, "spawnWindow",  "(Ljava/lang/String;)V");
    // `evaluateJs(String snippet, long callback, long user)` — the two
    // longs carry a function pointer and an opaque user pointer that
    // the Java side hands back to us when it invokes
    // `Java_dev_swiftpwa_runtime_SwiftPWABridge_nativeEvalDone`.
    g_mid_evaluate_js   = (*env)->GetMethodID(env, cls, "evaluateJs",  "(Ljava/lang/String;JJ)V");
    g_mid_open_devtools = (*env)->GetMethodID(env, cls, "openDevTools","()V");
    // `runOnMain(long box)` — the box is the Swift-side closure pointer.
    g_mid_run_on_main   = (*env)->GetMethodID(env, cls, "runOnMain",   "(J)V");
    // `rpcCall(String method, String argsJson, long callback, long user)`
    // — generic dispatch entry point for the System* plugins.
    g_mid_rpc_call      = (*env)->GetMethodID(env, cls, "rpcCall",
                            "(Ljava/lang/String;Ljava/lang/String;JJ)V");
    (*env)->DeleteLocalRef(env, cls);
    return g_mid_post_to_page && g_mid_load_url && g_mid_set_title &&
           g_mid_set_fullscreen && g_mid_spawn_window && g_mid_evaluate_js &&
           g_mid_open_devtools && g_mid_run_on_main && g_mid_rpc_call;
}

// ---------------------------------------------------------------------
// JNI_OnLoad
// ---------------------------------------------------------------------

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void *reserved) {
    (void)reserved;
    g_vm = vm;
    return JNI_VERSION_1_6;
}

// ---------------------------------------------------------------------
// Logging
// ---------------------------------------------------------------------

void swiftpwa_android_log(const char *message_utf8) {
    if (!message_utf8) return;
    __android_log_print(ANDROID_LOG_INFO, LOG_TAG, "%s", message_utf8);
}

// ---------------------------------------------------------------------
// Inbound: Java -> Swift
// ---------------------------------------------------------------------

void swiftpwa_android_set_inbound_handler(swiftpwa_android_inbound_fn handler,
                                          void *user) {
    g_inbound_fn = handler;
    g_inbound_user = user;
}

void swiftpwa_android_dispatch_inbound(const char *json_utf8,
                                       const char *source_origin_utf8,
                                       int is_main_frame) {
    if (g_inbound_fn) {
        g_inbound_fn(json_utf8, source_origin_utf8, is_main_frame, g_inbound_user);
    }
}

// JNI entry: Kotlin's `SwiftPWABridge.nativeIngest(String json)` lands
// here. Class name + method name are pinned by Java's name-mangling.
//
// The fallback channel (`addJavascriptInterface`), which reports nothing
// about the calling frame.
JNIEXPORT void JNICALL
Java_dev_swiftpwa_runtime_SwiftPWABridge_nativeIngest(JNIEnv *env,
                                                       jobject self,
                                                       jstring json) {
    (void)self;
    if (!json) return;
    const char *utf = (*env)->GetStringUTFChars(env, json, NULL);
    if (!utf) return;
    swiftpwa_android_dispatch_inbound(utf, NULL, SWIFTPWA_FRAME_UNKNOWN);
    (*env)->ReleaseStringUTFChars(env, json, utf);
}

// JNI entry: Kotlin's
// `SwiftPWABridge.nativeIngestFromFrame(String json, String origin, boolean isMain)`.
// The `WebViewCompat.addWebMessageListener` channel, which does say which
// frame called.
JNIEXPORT void JNICALL
Java_dev_swiftpwa_runtime_SwiftPWABridge_nativeIngestFromFrame(JNIEnv *env,
                                                                jobject self,
                                                                jstring json,
                                                                jstring source_origin,
                                                                jboolean is_main_frame) {
    (void)self;
    if (!json) return;
    const char *utf = (*env)->GetStringUTFChars(env, json, NULL);
    if (!utf) return;
    const char *origin = NULL;
    if (source_origin) {
        origin = (*env)->GetStringUTFChars(env, source_origin, NULL);
    }
    swiftpwa_android_dispatch_inbound(
        utf, origin, is_main_frame ? SWIFTPWA_FRAME_MAIN : SWIFTPWA_FRAME_SUBFRAME);
    if (origin) {
        (*env)->ReleaseStringUTFChars(env, source_origin, origin);
    }
    (*env)->ReleaseStringUTFChars(env, json, utf);
}

// JNI entry: bridge attach. Caches the global ref and method IDs.
JNIEXPORT void JNICALL
Java_dev_swiftpwa_runtime_SwiftPWABridge_nativeAttach(JNIEnv *env,
                                                      jobject self,
                                                      jobject bridge) {
    (void)self;
    if (!bridge) return;
    jobject gref = (*env)->NewGlobalRef(env, bridge);
    if (!gref) return;
    if (!cache_method_ids(env, gref)) {
        (*env)->DeleteGlobalRef(env, gref);
        LOGE("nativeAttach: failed to cache bridge method IDs");
        return;
    }
    replace_bridge(env, gref);
    LOGI("bridge attached");
}

// JNI entry: bridge detach. Releases the global ref.
JNIEXPORT void JNICALL
Java_dev_swiftpwa_runtime_SwiftPWABridge_nativeDetach(JNIEnv *env,
                                                      jobject self) {
    (void)self;
    replace_bridge(env, NULL);
}

void swiftpwa_android_attach_bridge(void *bridge_ref) {
    // Allow Swift to install a pre-globalized ref directly. Rare; the
    // JNI entry above is the normal path.
    int attached = 0;
    JNIEnv *env = attach_env(&attached);
    if (!env) return;
    if (bridge_ref && !cache_method_ids(env, (jobject)bridge_ref)) {
        LOGE("attach_bridge: failed to cache bridge method IDs");
    } else {
        replace_bridge(env, (jobject)bridge_ref);
    }
    detach_env(attached);
}

void swiftpwa_android_detach_bridge(void) {
    int attached = 0;
    JNIEnv *env = attach_env(&attached);
    if (!env) return;
    replace_bridge(env, NULL);
    detach_env(attached);
}

int swiftpwa_android_bridge_is_attached(void) {
    pthread_mutex_lock(&g_bridge_mu);
    int is_attached = g_bridge_ref != NULL;
    pthread_mutex_unlock(&g_bridge_mu);
    return is_attached;
}

// ---------------------------------------------------------------------
// Outbound: Swift -> Java
// ---------------------------------------------------------------------

void swiftpwa_android_post_to_page(const char *json_utf8) {
    if (!json_utf8) return;
    int attached = 0;
    jobject bridge = NULL;
    JNIEnv *env = begin_call(&attached, &bridge);
    if (!env) return;
    jstring jstr = (*env)->NewStringUTF(env, json_utf8);
    if (jstr) {
        (*env)->CallVoidMethod(env, bridge, g_mid_post_to_page, jstr);
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionDescribe(env);
            (*env)->ExceptionClear(env);
        }
        (*env)->DeleteLocalRef(env, jstr);
    }
    end_call(env, attached, bridge);
}

void swiftpwa_android_load_url(const char *url_utf8) {
    if (!url_utf8) return;
    int attached = 0;
    jobject bridge = NULL;
    JNIEnv *env = begin_call(&attached, &bridge);
    if (!env) return;
    jstring jstr = (*env)->NewStringUTF(env, url_utf8);
    if (jstr) {
        (*env)->CallVoidMethod(env, bridge, g_mid_load_url, jstr);
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionDescribe(env);
            (*env)->ExceptionClear(env);
        }
        (*env)->DeleteLocalRef(env, jstr);
    }
    end_call(env, attached, bridge);
}

void swiftpwa_android_set_title(const char *title_utf8) {
    if (!title_utf8) return;
    int attached = 0;
    jobject bridge = NULL;
    JNIEnv *env = begin_call(&attached, &bridge);
    if (!env) return;
    jstring jstr = (*env)->NewStringUTF(env, title_utf8);
    if (jstr) {
        (*env)->CallVoidMethod(env, bridge, g_mid_set_title, jstr);
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionDescribe(env);
            (*env)->ExceptionClear(env);
        }
        (*env)->DeleteLocalRef(env, jstr);
    }
    end_call(env, attached, bridge);
}

void swiftpwa_android_set_fullscreen(int on) {
    int attached = 0;
    jobject bridge = NULL;
    JNIEnv *env = begin_call(&attached, &bridge);
    if (!env) return;
    (*env)->CallVoidMethod(env, bridge, g_mid_set_fullscreen, on ? JNI_TRUE : JNI_FALSE);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
    }
    end_call(env, attached, bridge);
}

void swiftpwa_android_spawn_window(const char *config_json_utf8) {
    if (!config_json_utf8) return;
    int attached = 0;
    jobject bridge = NULL;
    JNIEnv *env = begin_call(&attached, &bridge);
    if (!env) return;
    jstring jstr = (*env)->NewStringUTF(env, config_json_utf8);
    if (jstr) {
        (*env)->CallVoidMethod(env, bridge, g_mid_spawn_window, jstr);
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionDescribe(env);
            (*env)->ExceptionClear(env);
        }
        (*env)->DeleteLocalRef(env, jstr);
    }
    end_call(env, attached, bridge);
}

// Heap-boxed pair carried through `evaluateJs`'s long arguments.
struct eval_box {
    swiftpwa_android_eval_done_fn done;
    void *user;
};

void swiftpwa_android_evaluate_js(const char *snippet_utf8,
                                  swiftpwa_android_eval_done_fn done,
                                  void *user) {
    if (!snippet_utf8 || !done) {
        if (done) done(NULL, "swiftpwa: bridge not attached", user);
        return;
    }
    int attached = 0;
    jobject bridge = NULL;
    JNIEnv *env = begin_call(&attached, &bridge);
    if (!env) {
        done(NULL, "swiftpwa: bridge not attached", user);
        return;
    }
    struct eval_box *box = (struct eval_box *)malloc(sizeof(*box));
    if (!box) {
        done(NULL, "swiftpwa: out of memory", user);
        end_call(env, attached, bridge);
        return;
    }
    box->done = done;
    box->user = user;
    jstring jstr = (*env)->NewStringUTF(env, snippet_utf8);
    if (jstr) {
        (*env)->CallVoidMethod(env, bridge, g_mid_evaluate_js,
                               jstr,
                               (jlong)(uintptr_t)box,
                               (jlong)0);
        if ((*env)->ExceptionCheck(env)) {
            (*env)->ExceptionDescribe(env);
            (*env)->ExceptionClear(env);
            // Don't free `box` here — Java may still call us back; if
            // the JNI call genuinely failed we leak one struct per
            // invocation, which is acceptable for an exceptional path.
        }
        (*env)->DeleteLocalRef(env, jstr);
    } else {
        free(box);
        done(NULL, "swiftpwa: failed to allocate JNI string", user);
    }
    end_call(env, attached, bridge);
}

// JNI entry: Kotlin calls back here when `evaluateJavascript` resolves.
JNIEXPORT void JNICALL
Java_dev_swiftpwa_runtime_SwiftPWABridge_nativeEvalDone(JNIEnv *env,
                                                        jobject self,
                                                        jstring result_or_null,
                                                        jstring error_or_null,
                                                        jlong   box_ptr,
                                                        jlong   user_ptr) {
    (void)self;
    (void)user_ptr;
    struct eval_box *box = (struct eval_box *)(uintptr_t)box_ptr;
    if (!box) return;
    const char *result_utf = NULL;
    const char *error_utf = NULL;
    if (result_or_null) {
        result_utf = (*env)->GetStringUTFChars(env, result_or_null, NULL);
    }
    if (error_or_null) {
        error_utf = (*env)->GetStringUTFChars(env, error_or_null, NULL);
    }
    box->done(result_utf, error_utf, box->user);
    if (result_utf) (*env)->ReleaseStringUTFChars(env, result_or_null, result_utf);
    if (error_utf)  (*env)->ReleaseStringUTFChars(env, error_or_null, error_utf);
    free(box);
}

void swiftpwa_android_open_devtools(void) {
    int attached = 0;
    jobject bridge = NULL;
    JNIEnv *env = begin_call(&attached, &bridge);
    if (!env) return;
    (*env)->CallVoidMethod(env, bridge, g_mid_open_devtools);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
    }
    end_call(env, attached, bridge);
}

// ---------------------------------------------------------------------
// Generic RPC: Swift -> Kotlin -> Android API -> result JSON
// ---------------------------------------------------------------------

// Heap-boxed pair carried through `rpcCall`'s long arguments. Matches
// the shape of `eval_box`; same lifecycle — the Kotlin side calls
// `nativeRpcDone` exactly once per `rpcCall`, and that call frees the
// box.
struct rpc_box {
    swiftpwa_android_rpc_done_fn done;
    void *user;
};

void swiftpwa_android_rpc(const char *method_utf8,
                          const char *args_json_utf8,
                          swiftpwa_android_rpc_done_fn done,
                          void *user) {
    if (!method_utf8 || !done) {
        if (done) done(NULL, "swiftpwa: invalid arguments to rpc()", user);
        return;
    }
    int attached = 0;
    jobject bridge = NULL;
    JNIEnv *env = begin_call(&attached, &bridge);
    if (!env) {
        done(NULL, "swiftpwa: bridge not attached", user);
        return;
    }
    struct rpc_box *box = (struct rpc_box *)malloc(sizeof(*box));
    if (!box) {
        done(NULL, "swiftpwa: out of memory", user);
        end_call(env, attached, bridge);
        return;
    }
    box->done = done;
    box->user = user;
    jstring jmethod = (*env)->NewStringUTF(env, method_utf8);
    jstring jargs = args_json_utf8 ? (*env)->NewStringUTF(env, args_json_utf8) : NULL;
    if (!jmethod) {
        free(box);
        done(NULL, "swiftpwa: failed to allocate JNI method string", user);
        end_call(env, attached, bridge);
        return;
    }
    (*env)->CallVoidMethod(env, bridge, g_mid_rpc_call,
                           jmethod, jargs,
                           (jlong)(uintptr_t)box,
                           (jlong)0);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
        // The Kotlin side may not have invoked `nativeRpcDone` if the
        // call faulted before reaching its own try/catch. Fail the
        // continuation here so Swift doesn't hang. The Kotlin-side
        // wrapper *does* try/catch and report errors via
        // `nativeRpcDone`, so this branch is the safety net for
        // pre-dispatch faults (NewStringUTF OOM in JVM, etc.).
        free(box);
        done(NULL, "swiftpwa: rpc dispatch threw a JVM exception", user);
    }
    if (jmethod) (*env)->DeleteLocalRef(env, jmethod);
    if (jargs)   (*env)->DeleteLocalRef(env, jargs);
    end_call(env, attached, bridge);
}

// JNI entry: Kotlin invokes this exactly once per `rpcCall` to deliver
// the result (or error) back to the Swift continuation.
JNIEXPORT void JNICALL
Java_dev_swiftpwa_runtime_SwiftPWABridge_nativeRpcDone(JNIEnv *env,
                                                       jobject self,
                                                       jstring result_or_null,
                                                       jstring error_or_null,
                                                       jlong   box_ptr,
                                                       jlong   user_ptr) {
    (void)self;
    (void)user_ptr;
    struct rpc_box *box = (struct rpc_box *)(uintptr_t)box_ptr;
    if (!box) return;
    const char *result_utf = NULL;
    const char *error_utf = NULL;
    if (result_or_null) {
        result_utf = (*env)->GetStringUTFChars(env, result_or_null, NULL);
    }
    if (error_or_null) {
        error_utf = (*env)->GetStringUTFChars(env, error_or_null, NULL);
    }
    box->done(result_utf, error_utf, box->user);
    if (result_utf) (*env)->ReleaseStringUTFChars(env, result_or_null, result_utf);
    if (error_utf)  (*env)->ReleaseStringUTFChars(env, error_or_null, error_utf);
    free(box);
}

// ---------------------------------------------------------------------
// Host event channel (Kotlin -> Swift, one-way)
// ---------------------------------------------------------------------

void swiftpwa_android_set_host_event_handler(swiftpwa_android_host_event_fn handler,
                                             void *user) {
    // Install the handler and drain anything that arrived before it existed,
    // preserving arrival order. Copy the pending list out under the lock, then
    // invoke the handler outside it (the handler routes into Swift, which may
    // re-enter this shim — never call it while holding our mutex).
    char *drain[SWIFTPWA_HOST_EVENT_BUF_MAX];
    int n = 0;
    pthread_mutex_lock(&g_host_event_mu);
    g_host_event_fn = handler;
    g_host_event_user = user;
    if (handler) {
        n = g_host_event_pending_n;
        for (int i = 0; i < n; i++) {
            drain[i] = g_host_event_pending[i];
            g_host_event_pending[i] = NULL;
        }
        g_host_event_pending_n = 0;
    }
    pthread_mutex_unlock(&g_host_event_mu);
    for (int i = 0; i < n; i++) {
        handler(drain[i], user);
        free(drain[i]);
    }
}

void swiftpwa_android_dispatch_host_event(const char *json_utf8) {
    if (!json_utf8) return;
    pthread_mutex_lock(&g_host_event_mu);
    swiftpwa_android_host_event_fn fn = g_host_event_fn;
    void *user = g_host_event_user;
    if (!fn) {
        // No handler yet — buffer a copy (dropping on overflow) so a launch
        // intent isn't lost to the onCreate-vs-swiftPwaMain race.
        if (g_host_event_pending_n < SWIFTPWA_HOST_EVENT_BUF_MAX) {
            char *dup = strdup(json_utf8);
            if (dup) g_host_event_pending[g_host_event_pending_n++] = dup;
        }
        pthread_mutex_unlock(&g_host_event_mu);
        return;
    }
    pthread_mutex_unlock(&g_host_event_mu);
    fn(json_utf8, user);
}

// JNI entry: Kotlin's `SwiftPWABridge.nativeHostEvent(String json)`
// lands here from a binder / broadcast-receiver thread.
JNIEXPORT void JNICALL
Java_dev_swiftpwa_runtime_SwiftPWABridge_nativeHostEvent(JNIEnv *env,
                                                          jobject self,
                                                          jstring json) {
    (void)self;
    if (!json) return;
    const char *utf = (*env)->GetStringUTFChars(env, json, NULL);
    if (!utf) return;
    swiftpwa_android_dispatch_host_event(utf);
    (*env)->ReleaseStringUTFChars(env, json, utf);
}

// ---------------------------------------------------------------------
// Main-thread dispatch
// ---------------------------------------------------------------------

void swiftpwa_android_set_main_runner(swiftpwa_android_main_fn run) {
    g_main_fn = run;
}

void swiftpwa_android_post_main(void *box) {
    int attached = 0;
    jobject bridge = NULL;
    JNIEnv *env = begin_call(&attached, &bridge);
    if (!env) {
        // No bridge yet — drop on the floor. Caller's invariant is
        // that they install the bridge before posting; if they didn't,
        // we'd otherwise leak the box.
        if (g_main_fn) g_main_fn(box); // best-effort: run inline
        return;
    }
    (*env)->CallVoidMethod(env, bridge, g_mid_run_on_main, (jlong)(uintptr_t)box);
    if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionDescribe(env);
        (*env)->ExceptionClear(env);
    }
    end_call(env, attached, bridge);
}

void swiftpwa_android_run_main_box(void *box) {
    if (g_main_fn) g_main_fn(box);
}

// ---------------------------------------------------------------------
// libdispatch main queue -> the UI thread's Looper
// ---------------------------------------------------------------------

static swiftpwa_android_drain_fn g_drain_fn = NULL;

static int main_queue_ready(int fd, int events, void *data) {
    (void)fd;
    (void)events;
    (void)data;
    // The Swift side reads the eventfd before draining: epoll here is
    // level-triggered, so a watch that only drained would re-fire forever.
    if (g_drain_fn) g_drain_fn();
    return 1; // keep the watch
}

int swiftpwa_android_watch_main_queue(int fd, swiftpwa_android_drain_fn drain) {
    if (fd < 0 || !drain) return 0;
    ALooper *looper = ALooper_forThread();
    if (!looper) return 0;
    g_drain_fn = drain;
    // ident is ignored when a callback is supplied.
    return ALooper_addFd(looper, fd, 0, ALOOPER_EVENT_INPUT, main_queue_ready, NULL) == 1;
}

// JNI entry: Kotlin's `Runnable.run()` JNI-calls into here.
JNIEXPORT void JNICALL
Java_dev_swiftpwa_runtime_SwiftPWABridge_nativeRunMain(JNIEnv *env,
                                                       jobject self,
                                                       jlong box_ptr) {
    (void)env;
    (void)self;
    swiftpwa_android_run_main_box((void *)(uintptr_t)box_ptr);
}

// ---------------------------------------------------------------------
// Navigation policy
// ---------------------------------------------------------------------

void swiftpwa_android_set_navigation_handler(swiftpwa_android_navigation_fn handler,
                                             void *user) {
    g_navigation_fn = handler;
    g_navigation_user = user;
}

int swiftpwa_android_dispatch_navigation(const char *uri, int is_main_frame) {
    if (!g_navigation_fn || !uri) return SWIFTPWA_NAV_ALLOW;
    return g_navigation_fn(uri, is_main_frame, g_navigation_user);
}

// JNI entry: `WebViewClient.shouldOverrideUrlLoading` calls in here and needs
// an answer before it returns, so unlike the RPC path this is synchronous.
JNIEXPORT jint JNICALL
Java_dev_swiftpwa_runtime_SwiftPWABridge_nativeDecideNavigation(JNIEnv *env,
                                                                 jobject self,
                                                                 jstring uri,
                                                                 jboolean is_main_frame) {
    (void)self;
    if (!uri) return SWIFTPWA_NAV_ALLOW;
    const char *chars = (*env)->GetStringUTFChars(env, uri, NULL);
    if (!chars) return SWIFTPWA_NAV_ALLOW;
    int decision = swiftpwa_android_dispatch_navigation(chars, is_main_frame ? 1 : 0);
    (*env)->ReleaseStringUTFChars(env, uri, chars);
    return (jint)decision;
}

// ---------------------------------------------------------------------
// Served directories
// ---------------------------------------------------------------------

void swiftpwa_android_set_mount_resolver(swiftpwa_android_mount_resolve_fn handler,
                                         void *user) {
    g_mount_resolve_fn = handler;
    g_mount_resolve_user = user;
}

char *swiftpwa_android_dispatch_mount_resolve(const char *url) {
    if (!g_mount_resolve_fn || !url) return NULL;
    return g_mount_resolve_fn(url, g_mount_resolve_user);
}

// JNI entry: `WebViewClient.shouldInterceptRequest` asks, on a WebView worker
// thread, whether this URL falls under a directory the app mounted at runtime.
// Synchronous for the same reason `nativeDecideNavigation` is — the answer has
// to be in hand before the method returns.
JNIEXPORT jstring JNICALL
Java_dev_swiftpwa_runtime_SwiftPWABridge_nativeResolveMount(JNIEnv *env,
                                                             jobject self,
                                                             jstring url) {
    (void)self;
    if (!url) return NULL;
    const char *chars = (*env)->GetStringUTFChars(env, url, NULL);
    if (!chars) return NULL;
    char *json = swiftpwa_android_dispatch_mount_resolve(chars);
    (*env)->ReleaseStringUTFChars(env, url, chars);
    if (!json) return NULL;
    jstring result = (*env)->NewStringUTF(env, json);
    free(json);
    return result;
}

// ---------------------------------------------------------------------
// Lifecycle
// ---------------------------------------------------------------------

void swiftpwa_android_set_quit_handler(swiftpwa_android_quit_fn handler,
                                       void *user) {
    g_quit_fn = handler;
    g_quit_user = user;
}

void swiftpwa_android_dispatch_quit(int exit_code) {
    if (g_quit_fn) g_quit_fn(exit_code, g_quit_user);
}

JNIEXPORT void JNICALL
Java_dev_swiftpwa_runtime_SwiftPWABridge_nativeQuit(JNIEnv *env,
                                                    jobject self,
                                                    jint exit_code) {
    (void)env;
    (void)self;
    swiftpwa_android_dispatch_quit((int)exit_code);
}

#else // !__ANDROID__

// Host-platform stubs. These let the C target compile to an empty
// object on dev machines so the rest of the package graph stays
// whole; none of these are reachable since the Swift backend is
// itself `#if os(Android)`-guarded.

void swiftpwa_android_log(const char *m) { (void)m; }
void swiftpwa_android_set_navigation_handler(swiftpwa_android_navigation_fn h, void *u) { (void)h; (void)u; }
int  swiftpwa_android_dispatch_navigation(const char *u, int m) { (void)u; (void)m; return 0; }
void swiftpwa_android_set_mount_resolver(swiftpwa_android_mount_resolve_fn h, void *u) { (void)h; (void)u; }
char *swiftpwa_android_dispatch_mount_resolve(const char *u) { (void)u; return NULL; }
void swiftpwa_android_set_inbound_handler(swiftpwa_android_inbound_fn h, void *u) { (void)h; (void)u; }
void swiftpwa_android_dispatch_inbound(const char *j, const char *o, int m) { (void)j; (void)o; (void)m; }
void swiftpwa_android_attach_bridge(void *b) { (void)b; }
void swiftpwa_android_detach_bridge(void) {}
int  swiftpwa_android_bridge_is_attached(void) { return 0; }
void swiftpwa_android_post_to_page(const char *j) { (void)j; }
void swiftpwa_android_load_url(const char *u) { (void)u; }
void swiftpwa_android_set_title(const char *t) { (void)t; }
void swiftpwa_android_set_fullscreen(int o) { (void)o; }
void swiftpwa_android_spawn_window(const char *c) { (void)c; }
void swiftpwa_android_evaluate_js(const char *s, swiftpwa_android_eval_done_fn d, void *u) {
    if (d) d(NULL, "swiftpwa: not running on Android", u);
    (void)s;
}
void swiftpwa_android_open_devtools(void) {}
void swiftpwa_android_rpc(const char *m, const char *a, swiftpwa_android_rpc_done_fn d, void *u) {
    (void)m; (void)a;
    if (d) d(NULL, "swiftpwa: not running on Android", u);
}
void swiftpwa_android_set_main_runner(swiftpwa_android_main_fn r) { (void)r; }
void swiftpwa_android_post_main(void *b) { (void)b; }
void swiftpwa_android_run_main_box(void *b) { (void)b; }
int  swiftpwa_android_watch_main_queue(int f, swiftpwa_android_drain_fn d) {
    (void)f; (void)d;
    return 0;
}
void swiftpwa_android_set_quit_handler(swiftpwa_android_quit_fn h, void *u) { (void)h; (void)u; }
void swiftpwa_android_dispatch_quit(int c) { (void)c; }
void swiftpwa_android_set_host_event_handler(swiftpwa_android_host_event_fn h, void *u) {
    (void)h; (void)u;
}
void swiftpwa_android_dispatch_host_event(const char *j) { (void)j; }

#endif // __ANDROID__
