#include <aaudio/AAudio.h>

#include "../../media-io/audio-resampler.h"
#include "../../util/deque.h"
#include "../../util/threading.h"
#include "../../util/platform.h"
#include "../../obs-internal.h"
#include "../../util/darray.h"

struct audio_monitor {
	obs_source_t *source;
	AAudioStream *stream;

	pthread_mutex_t mutex;
	struct deque new_data;
	audio_resampler_t *resampler;
	size_t max_size;
	uint32_t channels;

	volatile bool active;
	bool ignore;
	bool mutex_ready;
};

static void on_audio_pause(void *data, calldata_t *calldata)
{
	UNUSED_PARAMETER(calldata);
	struct audio_monitor *monitor = data;
	pthread_mutex_lock(&monitor->mutex);
	deque_free(&monitor->new_data);
	pthread_mutex_unlock(&monitor->mutex);
}

static void on_audio_playback(void *param, obs_source_t *source, const struct audio_data *audio_data,
			      bool muted __unused)
{
	struct audio_monitor *monitor = param;
	float vol = source->user_volume;

	if (!os_atomic_load_bool(&monitor->active))
		return;

	if (os_atomic_load_long(&source->activate_refs) == 0)
		return;

	uint8_t *resample_data[MAX_AV_PLANES];
	uint32_t resample_frames;
	uint64_t ts_offset;

	bool success = audio_resampler_resample(monitor->resampler, resample_data, &resample_frames, &ts_offset,
						(const uint8_t *const *)audio_data->data,
						(uint32_t)audio_data->frames);
	if (!success)
		return;

	uint32_t bytes = sizeof(float) * monitor->channels * resample_frames;

	if (!close_float(vol, 1.0f, EPSILON)) {
		float *cur = (float *)resample_data[0];
		float *end = cur + resample_frames * monitor->channels;

		while (cur < end)
			*(cur++) *= vol;
	}

	pthread_mutex_lock(&monitor->mutex);
	if (monitor->new_data.size + bytes > monitor->max_size) {
		size_t excess = monitor->new_data.size + bytes - monitor->max_size;
		excess -= excess % (sizeof(float) * monitor->channels);
		if (excess > monitor->new_data.size)
			excess = monitor->new_data.size;
		deque_pop_front(&monitor->new_data, NULL, excess);
	}
	deque_push_back(&monitor->new_data, resample_data[0], bytes);
	pthread_mutex_unlock(&monitor->mutex);
}

static aaudio_data_callback_result_t data_callback(AAudioStream *stream, void *user_data, void *audio_data,
						   int32_t frames)
{
	UNUSED_PARAMETER(stream);
	struct audio_monitor *monitor = user_data;
	size_t wanted = (size_t)frames * monitor->channels * sizeof(float);

	pthread_mutex_lock(&monitor->mutex);
	size_t available = monitor->new_data.size;
	available -= available % (monitor->channels * sizeof(float));
	size_t copy = available < wanted ? available : wanted;
	if (copy)
		deque_pop_front(&monitor->new_data, audio_data, copy);
	pthread_mutex_unlock(&monitor->mutex);

	if (copy < wanted)
		memset((uint8_t *)audio_data + copy, 0, wanted - copy);

	return AAUDIO_CALLBACK_RESULT_CONTINUE;
}

extern bool devices_match(const char *id1, const char *id2);

static bool audio_monitor_init(struct audio_monitor *monitor, obs_source_t *source)
{
	const struct audio_output_info *info = audio_output_get_info(obs->audio.audio);
	uint32_t channels = get_audio_channels(info->speakers);

	monitor->source = source;
	monitor->channels = channels;
	monitor->max_size = channels * sizeof(float) * info->samples_per_sec / 5;

	pthread_mutex_init_value(&monitor->mutex);

	const char *uid = obs->audio.monitoring_device_id;
	if (!uid || !*uid)
		return false;

	if (source->info.output_flags & OBS_SOURCE_DO_NOT_SELF_MONITOR) {
		obs_data_t *s = obs_source_get_settings(source);
		const char *s_dev_id = obs_data_get_string(s, "device_id");
		bool match = devices_match(s_dev_id, uid);
		obs_data_release(s);

		if (match) {
			monitor->ignore = true;
			return true;
		}
	}

	if (pthread_mutex_init(&monitor->mutex, NULL) != 0) {
		blog(LOG_WARNING, "%s: %s", __FUNCTION__, "Failed to init mutex");
		return false;
	}
	monitor->mutex_ready = true;

	struct resample_info from = {.samples_per_sec = info->samples_per_sec,
				     .speakers = info->speakers,
				     .format = AUDIO_FORMAT_FLOAT_PLANAR};
	struct resample_info to = {.samples_per_sec = info->samples_per_sec,
				   .speakers = info->speakers,
				   .format = AUDIO_FORMAT_FLOAT};

	monitor->resampler = audio_resampler_create(&to, &from);
	if (!monitor->resampler) {
		blog(LOG_WARNING, "%s: %s", __FUNCTION__, "Failed to create resampler");
		return false;
	}

	AAudioStreamBuilder *builder = NULL;
	if (AAudio_createStreamBuilder(&builder) != AAUDIO_OK)
		return false;

	AAudioStreamBuilder_setDirection(builder, AAUDIO_DIRECTION_OUTPUT);
	AAudioStreamBuilder_setFormat(builder, AAUDIO_FORMAT_PCM_FLOAT);
	AAudioStreamBuilder_setSharingMode(builder, AAUDIO_SHARING_MODE_SHARED);
	AAudioStreamBuilder_setPerformanceMode(builder, AAUDIO_PERFORMANCE_MODE_LOW_LATENCY);
	AAudioStreamBuilder_setUsage(builder, AAUDIO_USAGE_MEDIA);
	AAudioStreamBuilder_setSampleRate(builder, (int32_t)info->samples_per_sec);
	AAudioStreamBuilder_setChannelCount(builder, (int32_t)channels);
	AAudioStreamBuilder_setDataCallback(builder, data_callback, monitor);

	aaudio_result_t result = AAudioStreamBuilder_openStream(builder, &monitor->stream);
	AAudioStreamBuilder_delete(builder);

	if (result != AAUDIO_OK) {
		blog(LOG_WARNING, "%s: failed to open the output stream: %s", __FUNCTION__,
		     AAudio_convertResultToText(result));
		monitor->stream = NULL;
		return false;
	}

	result = AAudioStream_requestStart(monitor->stream);
	if (result != AAUDIO_OK) {
		blog(LOG_WARNING, "%s: failed to start the output stream: %s", __FUNCTION__,
		     AAudio_convertResultToText(result));
		return false;
	}

	monitor->active = true;
	return true;
}

static void audio_monitor_free(struct audio_monitor *monitor)
{
	if (monitor->source) {
		obs_source_remove_audio_capture_callback(monitor->source, on_audio_playback, monitor);
		obs_source_remove_audio_pause_callback(monitor->source, on_audio_pause, monitor);
	}

	if (monitor->stream) {
		AAudioStream_requestStop(monitor->stream);
		AAudioStream_close(monitor->stream);
		monitor->stream = NULL;
	}

	audio_resampler_destroy(monitor->resampler);
	deque_free(&monitor->new_data);
	if (monitor->mutex_ready)
		pthread_mutex_destroy(&monitor->mutex);
}

static void audio_monitor_init_final(struct audio_monitor *monitor)
{
	if (monitor->ignore)
		return;

	obs_source_add_audio_capture_callback(monitor->source, on_audio_playback, monitor);
	obs_source_add_audio_pause_callback(monitor->source, on_audio_pause, monitor);
}

struct audio_monitor *audio_monitor_create(obs_source_t *source)
{
	struct audio_monitor *monitor = bzalloc(sizeof(*monitor));

	if (!audio_monitor_init(monitor, source))
		goto fail;

	pthread_mutex_lock(&obs->audio.monitoring_mutex);
	da_push_back(obs->audio.monitors, &monitor);
	pthread_mutex_unlock(&obs->audio.monitoring_mutex);

	audio_monitor_init_final(monitor);
	return monitor;

fail:
	audio_monitor_free(monitor);
	bfree(monitor);
	return NULL;
}

void audio_monitor_reset(struct audio_monitor *monitor)
{
	obs_source_t *source = monitor->source;
	audio_monitor_free(monitor);
	memset(monitor, 0, sizeof(*monitor));

	if (audio_monitor_init(monitor, source))
		audio_monitor_init_final(monitor);
}

void audio_monitor_destroy(struct audio_monitor *monitor)
{
	if (monitor) {
		audio_monitor_free(monitor);

		pthread_mutex_lock(&obs->audio.monitoring_mutex);
		da_erase_item(obs->audio.monitors, &monitor);
		pthread_mutex_unlock(&obs->audio.monitoring_mutex);

		bfree(monitor);
	}
}

bool obs_audio_monitoring_available(void)
{
	return true;
}

void obs_enum_audio_monitoring_devices(obs_enum_audio_device_cb cb, void *data)
{
	cb(data, "Default", "default");
}

bool devices_match(const char *id1, const char *id2)
{
	if (!id1 || !id2)
		return false;
	return strcmp(id1, id2) == 0 || ((!*id1 || !strcmp(id1, "default")) && (!*id2 || !strcmp(id2, "default")));
}
