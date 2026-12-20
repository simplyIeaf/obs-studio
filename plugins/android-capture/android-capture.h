#pragma once

#include <jni.h>
#include <obs-module.h>

#include <android/native_window.h>

void android_output_audio_data(const void *data, uint32_t frames, uint32_t sample_rate);

void android_jni_register_keepalive(void);
void android_jni_video_start(void);
void android_jni_video_stop(void);
void android_jni_audio_start(void);
void android_jni_audio_stop(void);
void android_jni_request_access(void);
int android_jni_display_rotation(void);
bool android_jni_has_permission(bool camera);
void android_jni_ask_permission(bool camera);
void android_camera_permission_granted(void);

ANativeWindow *android_screen_resize(JNIEnv *env, int width, int height);
JNIEnv *android_jni_env(bool *attached);
jobject android_jni_create_texture(JNIEnv *env, int width, int height);
void android_screen_frame_available(void);
void android_jni_env_release(bool attached);

void android_browser_frame(int64_t id, const uint8_t *data, uint32_t width, uint32_t height);
void android_jni_browser_apply(bool create, int64_t id, const char *url, const char *css, int width, int height,
			       int fps, bool shutdown);
void android_jni_browser_destroy(int64_t id);
void android_jni_browser_refresh(int64_t id);
void android_jni_browser_visible(int64_t id, bool visible);
void android_jni_browser_input(int64_t id, int kind, int a, int b, int c, int d, const char *text);
