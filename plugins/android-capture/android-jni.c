#include "android-capture.h"

#include <obs-android.h>
#include <util/platform.h>

#include <android/native_window_jni.h>

static JavaVM *java_vm;
static jclass capture_class;

JNIEXPORT jint JNICALL JNI_OnLoad(JavaVM *vm, void *reserved)
{
	UNUSED_PARAMETER(reserved);
	JNIEnv *env = NULL;

	if ((*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6) != JNI_OK)
		return JNI_ERR;

	jclass local = (*env)->FindClass(env, "com/obsproject/studio/ObsCapture");
	if (!local)
		return JNI_ERR;

	capture_class = (*env)->NewGlobalRef(env, local);
	(*env)->DeleteLocalRef(env, local);
	java_vm = vm;
	return JNI_VERSION_1_6;
}

static JNIEnv *attach(bool *attached)
{
	JNIEnv *env = NULL;
	*attached = false;

	if (!java_vm)
		return NULL;

	if ((*java_vm)->GetEnv(java_vm, (void **)&env, JNI_VERSION_1_6) == JNI_OK)
		return env;

	if ((*java_vm)->AttachCurrentThread(java_vm, &env, NULL) != JNI_OK)
		return NULL;

	*attached = true;
	return env;
}

static void detach(bool attached)
{
	if (attached)
		(*java_vm)->DetachCurrentThread(java_vm);
}

JNIEnv *android_jni_env(bool *attached)
{
	return attach(attached);
}

void android_jni_env_release(bool attached)
{
	detach(attached);
}

static void call_void(const char *name)
{
	bool attached;
	JNIEnv *env = attach(&attached);
	if (!env)
		return;

	jmethodID method = (*env)->GetStaticMethodID(env, capture_class, name, "()V");
	if (method)
		(*env)->CallStaticVoidMethod(env, capture_class, method);
	if ((*env)->ExceptionCheck(env)) {
		(*env)->ExceptionDescribe(env);
		(*env)->ExceptionClear(env);
	}

	detach(attached);
}

static void keepalive_callback(bool active)
{
	bool attached;
	JNIEnv *env = attach(&attached);
	if (!env)
		return;

	jmethodID method = (*env)->GetStaticMethodID(env, capture_class, "keepAlive", "(Z)V");
	if (method)
		(*env)->CallStaticVoidMethod(env, capture_class, method, active ? JNI_TRUE : JNI_FALSE);
	if ((*env)->ExceptionCheck(env)) {
		(*env)->ExceptionDescribe(env);
		(*env)->ExceptionClear(env);
	}

	detach(attached);
}

void android_jni_register_keepalive(void)
{
	obs_android_set_keepalive_callback(keepalive_callback);
}

void android_jni_video_start(void)
{
	call_void("startVideo");
}

void android_jni_video_stop(void)
{
	call_void("stopVideo");
}

void android_jni_audio_start(void)
{
	call_void("startAudio");
}

void android_jni_audio_stop(void)
{
	call_void("stopAudio");
}

void android_jni_request_access(void)
{
	call_void("requestAccess");
}

int android_jni_display_rotation(void)
{
	bool attached;
	JNIEnv *env = attach(&attached);
	if (!env)
		return 0;

	int rotation = 0;
	jmethodID method = (*env)->GetStaticMethodID(env, capture_class, "displayRotation", "()I");
	if (method)
		rotation = (*env)->CallStaticIntMethod(env, capture_class, method);
	if ((*env)->ExceptionCheck(env))
		(*env)->ExceptionClear(env);

	detach(attached);
	return rotation;
}

void android_jni_browser_apply(bool create, int64_t id, const char *url, const char *css, int width, int height,
			       int fps, bool shutdown)
{
	bool attached;
	JNIEnv *env = attach(&attached);
	if (!env)
		return;

	jmethodID method = (*env)->GetStaticMethodID(env, capture_class, create ? "browserCreate" : "browserUpdate",
						      "(JLjava/lang/String;Ljava/lang/String;IIIZ)V");
	jstring jurl = (*env)->NewStringUTF(env, url ? url : "");
	jstring jcss = (*env)->NewStringUTF(env, css ? css : "");

	if (method && jurl && jcss)
		(*env)->CallStaticVoidMethod(env, capture_class, method, (jlong)id, jurl, jcss, (jint)width, (jint)height,
					     (jint)fps, shutdown ? JNI_TRUE : JNI_FALSE);
	if ((*env)->ExceptionCheck(env)) {
		(*env)->ExceptionDescribe(env);
		(*env)->ExceptionClear(env);
	}

	if (jurl)
		(*env)->DeleteLocalRef(env, jurl);
	if (jcss)
		(*env)->DeleteLocalRef(env, jcss);
	detach(attached);
}

static void call_browser(const char *name, int64_t id, const char *signature, bool flag, bool has_flag)
{
	bool attached;
	JNIEnv *env = attach(&attached);
	if (!env)
		return;

	jmethodID method = (*env)->GetStaticMethodID(env, capture_class, name, signature);
	if (method) {
		if (has_flag)
			(*env)->CallStaticVoidMethod(env, capture_class, method, (jlong)id,
						     flag ? JNI_TRUE : JNI_FALSE);
		else
			(*env)->CallStaticVoidMethod(env, capture_class, method, (jlong)id);
	}
	if ((*env)->ExceptionCheck(env)) {
		(*env)->ExceptionDescribe(env);
		(*env)->ExceptionClear(env);
	}

	detach(attached);
}

void android_jni_browser_destroy(int64_t id)
{
	call_browser("browserDestroy", id, "(J)V", false, false);
}

void android_jni_browser_refresh(int64_t id)
{
	call_browser("browserRefresh", id, "(J)V", false, false);
}

void android_jni_browser_visible(int64_t id, bool visible)
{
	call_browser("browserVisible", id, "(JZ)V", visible, true);
}

void android_jni_browser_input(int64_t id, int kind, int a, int b, int c, int d, const char *text)
{
	bool attached;
	JNIEnv *env = attach(&attached);
	if (!env)
		return;

	jmethodID method =
		(*env)->GetStaticMethodID(env, capture_class, "browserInput", "(JIIIIILjava/lang/String;)V");
	if (method) {
		jstring jtext = (*env)->NewStringUTF(env, text ? text : "");
		(*env)->CallStaticVoidMethod(env, capture_class, method, (jlong)id, (jint)kind, (jint)a, (jint)b,
					     (jint)c, (jint)d, jtext);
		(*env)->DeleteLocalRef(env, jtext);
	}
	if ((*env)->ExceptionCheck(env)) {
		(*env)->ExceptionDescribe(env);
		(*env)->ExceptionClear(env);
	}

	detach(attached);
}

JNIEXPORT void JNICALL Java_com_obsproject_studio_ObsCapture_nativeBrowserFrame(JNIEnv *env, jclass cls, jlong id,
										jobject buffer, jint width, jint height)
{
	UNUSED_PARAMETER(cls);
	const uint8_t *data = (*env)->GetDirectBufferAddress(env, buffer);
	if (data && width > 0 && height > 0)
		android_browser_frame((int64_t)id, data, (uint32_t)width, (uint32_t)height);
}

bool android_jni_has_permission(bool camera)
{
	bool attached;
	JNIEnv *env = attach(&attached);
	if (!env)
		return false;

	bool granted = false;
	jmethodID method = (*env)->GetStaticMethodID(env, capture_class, "hasPermission", "(Z)Z");
	if (method)
		granted = (*env)->CallStaticBooleanMethod(env, capture_class, method, camera ? JNI_TRUE : JNI_FALSE);
	if ((*env)->ExceptionCheck(env)) {
		(*env)->ExceptionClear(env);
		granted = false;
	}

	detach(attached);
	return granted;
}

void android_jni_ask_permission(bool camera)
{
	bool attached;
	JNIEnv *env = attach(&attached);
	if (!env)
		return;

	jmethodID method = (*env)->GetStaticMethodID(env, capture_class, "askPermission", "(Z)V");
	if (method)
		(*env)->CallStaticVoidMethod(env, capture_class, method, camera ? JNI_TRUE : JNI_FALSE);
	if ((*env)->ExceptionCheck(env))
		(*env)->ExceptionClear(env);

	detach(attached);
}

JNIEXPORT void JNICALL Java_com_obsproject_studio_ObsCapture_nativePermissionGranted(JNIEnv *env, jclass cls,
										     jboolean camera)
{
	UNUSED_PARAMETER(env);
	UNUSED_PARAMETER(cls);
	if (camera)
		android_camera_permission_granted();
}

JNIEXPORT jobject JNICALL Java_com_obsproject_studio_ObsCapture_nativeCreateSurface(JNIEnv *env, jclass cls,
										    jint width, jint height)
{
	UNUSED_PARAMETER(cls);
	ANativeWindow *window = android_screen_resize(env, width, height);
	return window ? ANativeWindow_toSurface(env, window) : NULL;
}

JNIEXPORT void JNICALL Java_com_obsproject_studio_ObsCapture_nativeNetworkChanged(JNIEnv *env, jclass cls)
{
	UNUSED_PARAMETER(env);
	UNUSED_PARAMETER(cls);
	os_network_change_notify();
}

JNIEXPORT void JNICALL Java_com_obsproject_studio_ObsCapture_nativeNetworkState(JNIEnv *env, jclass cls,
										 jboolean wifi, jboolean cellular)
{
	UNUSED_PARAMETER(env);
	UNUSED_PARAMETER(cls);
	os_network_set_interfaces(wifi ? "wifi" : NULL, cellular ? "cellular" : NULL);
}

JNIEXPORT void JNICALL Java_com_obsproject_studio_ObsCapture_nativeFrameAvailable(JNIEnv *env, jclass cls)
{
	UNUSED_PARAMETER(env);
	UNUSED_PARAMETER(cls);
	android_screen_frame_available();
}

jobject android_jni_create_texture(JNIEnv *env, int width, int height)
{
	jmethodID method = (*env)->GetStaticMethodID(env, capture_class, "createTexture",
						     "(II)Landroid/graphics/SurfaceTexture;");
	if (!method) {
		(*env)->ExceptionClear(env);
		return NULL;
	}

	jobject texture = (*env)->CallStaticObjectMethod(env, capture_class, method, width, height);
	if ((*env)->ExceptionCheck(env)) {
		(*env)->ExceptionClear(env);
		return NULL;
	}
	return texture;
}

JNIEXPORT jint JNICALL Java_com_obsproject_studio_ObsCapture_nativeCaptureLimit(JNIEnv *env, jclass cls)
{
	UNUSED_PARAMETER(env);
	UNUSED_PARAMETER(cls);
	struct obs_video_info info;
	if (!obs_get_video_info(&info))
		return 1280;

	uint32_t edge = info.base_width > info.base_height ? info.base_width : info.base_height;
	if (edge < 960)
		edge = 960;
	if (edge > 1920)
		edge = 1920;
	return (jint)edge;
}

JNIEXPORT void JNICALL Java_com_obsproject_studio_ObsCapture_nativeAudio(JNIEnv *env, jclass cls, jobject buffer,
									 jint frames, jint sample_rate)
{
	UNUSED_PARAMETER(cls);
	const void *data = (*env)->GetDirectBufferAddress(env, buffer);
	if (data && frames > 0)
		android_output_audio_data(data, (uint32_t)frames, (uint32_t)sample_rate);
}

JNIEXPORT void JNICALL Java_com_obsproject_studio_ObsCapture_nativeSetPaused(JNIEnv *env, jclass cls, jboolean paused)
{
	UNUSED_PARAMETER(env);
	UNUSED_PARAMETER(cls);
	obs_android_set_surfaces_paused(paused == JNI_TRUE);
}
