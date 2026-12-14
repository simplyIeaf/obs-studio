#include "ios-capture.h"

OBS_DECLARE_MODULE()
OBS_MODULE_USE_DEFAULT_LOCALE("ios-capture", "en-US")

MODULE_EXPORT const char *obs_module_description(void)
{
	return "iOS screen, camera, audio and browser capture";
}

bool obs_module_load(void)
{
	obs_register_source(&ios_input_audio_info);
	obs_register_source(&ios_camera_info);
	obs_register_source(&ios_browser_info);
	obs_register_source(&ios_screen_info);
	obs_register_source(&ios_output_audio_info);
	ios_compositor_start();
	return true;
}

void obs_module_unload(void)
{
	ios_compositor_stop();
}
