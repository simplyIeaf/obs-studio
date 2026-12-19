#pragma once

#include <stdint.h>

#define OBS_BROADCAST_PORT 49515
#define OBS_BROADCAST_MAGIC 0x4F425342u
#define OBS_BROADCAST_EXTENSION_ID "com.obsproject.studio.broadcast"

enum obs_broadcast_type {
	OBS_BROADCAST_VIDEO = 1,
	OBS_BROADCAST_AUDIO = 2,
	OBS_BROADCAST_HELLO = 3,
};

enum obs_broadcast_role {
	OBS_BROADCAST_ROLE_VIDEO = 1,
	OBS_BROADCAST_ROLE_AUDIO = 2,
};

#define OBS_BROADCAST_FLAG_DISCONTINUITY 0x80000000u

enum obs_broadcast_video_format {
	OBS_BROADCAST_FORMAT_BGRA = 1,
	OBS_BROADCAST_FORMAT_NV12_FULL = 2,
	OBS_BROADCAST_FORMAT_NV12_VIDEO = 3,
};

#define OBS_BROADCAST_FORMAT_SURFACE 0x100u
#define OBS_BROADCAST_FORMAT_MASK 0xFFu

#define OBS_BROADCAST_VIDEO_MATRIX_601 0x1u

#define OBS_BROADCAST_AUDIO_FLOAT 0x1u
#define OBS_BROADCAST_AUDIO_PLANAR 0x2u

struct obs_broadcast_header {
	uint32_t magic;
	uint32_t type;
	uint32_t format;
	uint32_t width;
	uint32_t height;
	uint32_t stride0;
	uint32_t stride1;
	uint32_t sample_rate;
	uint32_t channels;
	uint32_t bits;
	uint32_t frames;
	uint32_t flags;
	uint32_t payload;
	uint32_t surface_id;
	uint32_t orientation;
	uint32_t timestamp_low;
	uint32_t timestamp_high;
	uint32_t send_low;
	uint32_t send_high;
	uint32_t duration_low;
	uint32_t duration_high;
	uint32_t sequence;
	uint32_t role;
};
