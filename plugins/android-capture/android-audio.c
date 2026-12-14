#include "android-capture.h"

#include <aaudio/AAudio.h>
#include <util/darray.h>
#include <util/platform.h>
#include <util/threading.h>

static pthread_mutex_t output_mutex = PTHREAD_MUTEX_INITIALIZER;
static DARRAY(obs_source_t *) output_sources;

void android_output_audio_data(const void *data, uint32_t frames, uint32_t sample_rate)
{
	struct obs_source_audio audio = {
		.data[0] = data,
		.frames = frames,
		.speakers = SPEAKERS_STEREO,
		.format = AUDIO_FORMAT_FLOAT,
		.samples_per_sec = sample_rate,
		.timestamp = os_gettime_ns() - util_mul_div64(frames, 1000000000ULL, sample_rate),
	};

	pthread_mutex_lock(&output_mutex);
	for (size_t i = 0; i < output_sources.num; i++)
		obs_source_output_audio(output_sources.array[i], &audio);
	pthread_mutex_unlock(&output_mutex);
}

static const char *output_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("AndroidOutputCapture");
}

static void *output_create(obs_data_t *settings, obs_source_t *source)
{
	UNUSED_PARAMETER(settings);
	bool first;

	pthread_mutex_lock(&output_mutex);
	first = output_sources.num == 0;
	da_push_back(output_sources, &source);
	pthread_mutex_unlock(&output_mutex);

	if (first)
		android_jni_audio_start();

	return source;
}

static void output_destroy(void *data)
{
	obs_source_t *source = data;
	bool last;

	pthread_mutex_lock(&output_mutex);
	da_erase_item(output_sources, &source);
	last = output_sources.num == 0;
	if (last)
		da_free(output_sources);
	pthread_mutex_unlock(&output_mutex);

	if (last)
		android_jni_audio_stop();
}

static void audio_defaults(obs_data_t *settings)
{
	obs_data_set_default_string(settings, "device_id", "default");
}

static obs_properties_t *audio_properties(void *data)
{
	UNUSED_PARAMETER(data);
	obs_properties_t *properties = obs_properties_create();
	obs_property_t *devices = obs_properties_add_list(properties, "device_id", obs_module_text("Device"),
							  OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
	obs_property_list_add_string(devices, obs_module_text("Device.Default"), "default");
	return properties;
}

struct obs_source_info android_output_audio_info = {
	.id = "android_output_capture",
	.type = OBS_SOURCE_TYPE_INPUT,
	.output_flags = OBS_SOURCE_AUDIO | OBS_SOURCE_DO_NOT_DUPLICATE | OBS_SOURCE_DO_NOT_SELF_MONITOR,
	.get_name = output_name,
	.create = output_create,
	.destroy = output_destroy,
	.get_defaults = audio_defaults,
	.get_properties = audio_properties,
	.icon_type = OBS_ICON_TYPE_AUDIO_OUTPUT,
};

struct android_input {
	obs_source_t *source;
	AAudioStream *stream;
	pthread_t thread;
	os_event_t *stop;
	bool thread_active;
	bool asked;
};

static bool open_stream(struct android_input *input)
{
	AAudioStreamBuilder *builder = NULL;

	if (!android_jni_has_permission(false)) {
		if (!input->asked) {
			input->asked = true;
			android_jni_ask_permission(false);
		}
		return false;
	}

	if (AAudio_createStreamBuilder(&builder) != AAUDIO_OK)
		return false;

	AAudioStreamBuilder_setDirection(builder, AAUDIO_DIRECTION_INPUT);
	AAudioStreamBuilder_setFormat(builder, AAUDIO_FORMAT_PCM_FLOAT);
	AAudioStreamBuilder_setSharingMode(builder, AAUDIO_SHARING_MODE_SHARED);
	AAudioStreamBuilder_setSampleRate(builder, 48000);

	aaudio_result_t result = AAudioStreamBuilder_openStream(builder, &input->stream);
	AAudioStreamBuilder_delete(builder);

	if (result == AAUDIO_OK)
		result = AAudioStream_requestStart(input->stream);

	if (result != AAUDIO_OK) {
		blog(LOG_WARNING, "[android-capture] Failed to open the microphone: %s",
		     AAudio_convertResultToText(result));
		if (input->stream)
			AAudioStream_close(input->stream);
		input->stream = NULL;
		return false;
	}

	return true;
}

static void close_stream(struct android_input *input)
{
	if (input->stream) {
		AAudioStream_requestStop(input->stream);
		AAudioStream_close(input->stream);
		input->stream = NULL;
	}
}

static void *input_thread(void *data)
{
	struct android_input *input = data;
	float buffer[480 * 8];

	os_set_thread_name("android-audio-input");

	while (os_event_try(input->stop) == EAGAIN) {
		if (!input->stream && !open_stream(input)) {
			os_event_timedwait(input->stop, 2000);
			continue;
		}

		int32_t channels = AAudioStream_getChannelCount(input->stream);
		int32_t rate = AAudioStream_getSampleRate(input->stream);
		aaudio_result_t frames = AAudioStream_read(input->stream, buffer, 480, 100000000);

		if (frames < 0 || channels < 1 || channels > 8) {
			close_stream(input);
			os_event_timedwait(input->stop, 500);
			continue;
		}
		if (!frames)
			continue;

		struct obs_source_audio audio = {
			.data[0] = (const uint8_t *)buffer,
			.frames = (uint32_t)frames,
			.speakers = channels == 1 ? SPEAKERS_MONO : SPEAKERS_STEREO,
			.format = AUDIO_FORMAT_FLOAT,
			.samples_per_sec = (uint32_t)rate,
			.timestamp = os_gettime_ns() - util_mul_div64((uint64_t)frames, 1000000000ULL, rate),
		};

		if (channels <= 2)
			obs_source_output_audio(input->source, &audio);
	}

	close_stream(input);
	return NULL;
}

static const char *input_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("AndroidInputCapture");
}

static void input_destroy(void *data)
{
	struct android_input *input = data;

	if (input->thread_active) {
		os_event_signal(input->stop);
		pthread_join(input->thread, NULL);
	}

	os_event_destroy(input->stop);
	bfree(input);
}

static void *input_create(obs_data_t *settings, obs_source_t *source)
{
	UNUSED_PARAMETER(settings);
	struct android_input *input = bzalloc(sizeof(*input));
	input->source = source;

	if (os_event_init(&input->stop, OS_EVENT_TYPE_MANUAL) != 0) {
		bfree(input);
		return NULL;
	}

	input->thread_active = pthread_create(&input->thread, NULL, input_thread, input) == 0;
	return input;
}

struct obs_source_info android_input_audio_info = {
	.id = "android_input_capture",
	.type = OBS_SOURCE_TYPE_INPUT,
	.output_flags = OBS_SOURCE_AUDIO | OBS_SOURCE_DO_NOT_DUPLICATE,
	.get_name = input_name,
	.create = input_create,
	.destroy = input_destroy,
	.get_defaults = audio_defaults,
	.get_properties = audio_properties,
	.icon_type = OBS_ICON_TYPE_AUDIO_INPUT,
};
