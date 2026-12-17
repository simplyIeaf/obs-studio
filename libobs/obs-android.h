#pragma once

#include "obs.h"

#ifdef __cplusplus
extern "C" {
#endif

EXPORT void obs_android_set_data_path(const char *path);

EXPORT char *obs_android_get_data_dir(void);

EXPORT void obs_android_set_key_state(obs_key_combination_t combination, bool pressed);

EXPORT void obs_android_reset_key_states(void);

EXPORT void obs_android_set_surfaces_paused(bool paused);

EXPORT bool obs_android_surfaces_paused(void);

EXPORT void obs_android_set_keepalive_callback(void (*callback)(bool active));

EXPORT void obs_android_keepalive(bool active);

#ifdef __cplusplus
}
#endif
