#pragma once

#include <obs-module.h>

extern struct obs_source_info ios_input_audio_info;
extern struct obs_source_info ios_camera_info;
extern struct obs_source_info ios_browser_info;

extern struct obs_source_info ios_screen_info;
extern struct obs_source_info ios_output_audio_info;

enum ios_broadcast_kind {
	IOS_BROADCAST_VIDEO = 1,
	IOS_BROADCAST_AUDIO = 2,
};

void ios_broadcast_register(obs_source_t *source, enum ios_broadcast_kind kind);
void ios_broadcast_unregister(obs_source_t *source);
bool ios_broadcast_connected(void);
void ios_broadcast_launch_picker(void);

void ios_compositor_start(void);
void ios_compositor_stop(void);
