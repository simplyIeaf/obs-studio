#import <Foundation/Foundation.h>

#include "ios-capture.h"

static const char *screen_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("IOSScreenCapture");
}

static void *screen_create(obs_data_t *settings, obs_source_t *source)
{
	UNUSED_PARAMETER(settings);
	ios_broadcast_register(source, IOS_BROADCAST_VIDEO);

	if (!ios_broadcast_connected())
		ios_broadcast_launch_picker();

	return source;
}

static void screen_destroy(void *data)
{
	ios_broadcast_unregister(data);
}

static bool screen_start(obs_properties_t *properties, obs_property_t *property, void *data)
{
	UNUSED_PARAMETER(properties);
	UNUSED_PARAMETER(property);
	UNUSED_PARAMETER(data);
	ios_broadcast_launch_picker();
	return false;
}

static obs_properties_t *screen_properties(void *data)
{
	UNUSED_PARAMETER(data);
	obs_properties_t *properties = obs_properties_create();
	obs_properties_add_button2(properties, "start", obs_module_text("StartBroadcast"), screen_start, NULL);
	return properties;
}

struct obs_source_info ios_screen_info = {
	.id = "ios_screen_capture",
	.type = OBS_SOURCE_TYPE_INPUT,
	.output_flags = OBS_SOURCE_ASYNC_VIDEO | OBS_SOURCE_AUDIO | OBS_SOURCE_DO_NOT_DUPLICATE,
	.get_name = screen_name,
	.create = screen_create,
	.destroy = screen_destroy,
	.get_properties = screen_properties,
	.icon_type = OBS_ICON_TYPE_DESKTOP_CAPTURE,
};

static const char *output_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("IOSOutputCapture");
}

static void *output_create(obs_data_t *settings, obs_source_t *source)
{
	UNUSED_PARAMETER(settings);
	ios_broadcast_register(source, IOS_BROADCAST_AUDIO);

	if (!ios_broadcast_connected())
		ios_broadcast_launch_picker();

	return source;
}

static void output_destroy(void *data)
{
	ios_broadcast_unregister(data);
}

static obs_properties_t *output_properties(void *data)
{
	UNUSED_PARAMETER(data);
	obs_properties_t *properties = obs_properties_create();
	obs_properties_add_button2(properties, "start", obs_module_text("StartBroadcast"), screen_start, NULL);
	return properties;
}

struct obs_source_info ios_output_audio_info = {
	.id = "ios_output_capture",
	.type = OBS_SOURCE_TYPE_INPUT,
	.output_flags = OBS_SOURCE_AUDIO | OBS_SOURCE_DO_NOT_DUPLICATE,
	.get_name = output_name,
	.create = output_create,
	.destroy = output_destroy,
	.get_properties = output_properties,
	.icon_type = OBS_ICON_TYPE_AUDIO_OUTPUT,
};
