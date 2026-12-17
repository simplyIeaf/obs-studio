#include "android-capture.h"

OBS_DECLARE_MODULE()
OBS_MODULE_USE_DEFAULT_LOCALE("android-capture", "en-US")

MODULE_EXPORT const char *obs_module_description(void)
{
	return "Android screen, camera, audio and browser capture";
}

extern struct obs_source_info android_screen_info;
extern struct obs_source_info android_output_audio_info;
extern struct obs_source_info android_input_audio_info;
extern struct obs_source_info android_camera_info;
extern struct obs_source_info android_browser_info;

void android_encoders_register(void);

bool obs_module_load(void)
{
	obs_register_source(&android_screen_info);
	obs_register_source(&android_output_audio_info);
	obs_register_source(&android_input_audio_info);
	obs_register_source(&android_camera_info);
	obs_register_source(&android_browser_info);
	android_encoders_register();
	android_jni_register_keepalive();
	return true;
}
