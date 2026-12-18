#include "android-capture.h"

#include <string.h>
#include <media/NdkImageReader.h>
#include <util/darray.h>
#include <util/platform.h>
#include <util/util_uint64.h>
#include <util/threading.h>

static pthread_mutex_t frame_mutex = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t reader_mutex = PTHREAD_MUTEX_INITIALIZER;
static DARRAY(obs_source_t *) screen_sources;
static AImageReader *reader;
static uint64_t last_frame_ns;
static int32_t fitted_width;
static int32_t fitted_height;

static bool fit_item(obs_scene_t *scene, obs_sceneitem_t *item, void *param)
{
	UNUSED_PARAMETER(scene);
	const struct obs_video_info *info = param;
	obs_source_t *source = obs_sceneitem_get_source(item);

	if (source && strcmp(obs_source_get_id(source), "android_screen_capture") == 0) {
		struct vec2 bounds = {(float)info->base_width, (float)info->base_height};
		struct vec2 position = {bounds.x * 0.5f, bounds.y * 0.5f};

		obs_sceneitem_set_rot(item, 0.0f);
		obs_sceneitem_set_alignment(item, 0);
		obs_sceneitem_set_bounds_type(item, OBS_BOUNDS_SCALE_INNER);
		obs_sceneitem_set_bounds_alignment(item, 0);
		obs_sceneitem_set_bounds(item, &bounds);
		obs_sceneitem_set_pos(item, &position);
	}

	return true;
}

static bool fit_scene(void *param, obs_source_t *scene_source)
{
	obs_scene_t *scene = obs_scene_from_source(scene_source);
	if (scene)
		obs_scene_enum_items(scene, fit_item, param);
	return true;
}

static void fit_to_canvas(int32_t width, int32_t height)
{
	if (width == fitted_width && height == fitted_height)
		return;

	fitted_width = width;
	fitted_height = height;

	struct obs_video_info info;
	if (obs_get_video_info(&info))
		obs_enum_scenes(fit_scene, &info);
}

static void on_image(void *context, AImageReader *image_reader)
{
	UNUSED_PARAMETER(context);
	AImage *image = NULL;

	if (AImageReader_acquireLatestImage(image_reader, &image) != AMEDIA_OK || !image)
		return;

	struct obs_video_info info;
	uint64_t now = os_gettime_ns();
	if (obs_get_video_info(&info) && info.fps_num && info.fps_den) {
		uint64_t interval = util_mul_div64(info.fps_den, 1000000000ULL, info.fps_num);
		if (last_frame_ns && now - last_frame_ns < interval - interval / 8) {
			AImage_delete(image);
			return;
		}
	}
	last_frame_ns = now;

	int32_t width = 0;
	int32_t height = 0;
	int32_t stride = 0;
	uint8_t *data = NULL;
	int length = 0;

	AImage_getWidth(image, &width);
	AImage_getHeight(image, &height);
	AImage_getPlaneRowStride(image, 0, &stride);

	if (AImage_getPlaneData(image, 0, &data, &length) == AMEDIA_OK && data) {
		struct obs_source_frame frame = {
			.data[0] = data,
			.linesize[0] = (uint32_t)stride,
			.width = (uint32_t)width,
			.height = (uint32_t)height,
			.format = VIDEO_FORMAT_RGBA,
			.timestamp = os_gettime_ns(),
			.full_range = true,
		};

		pthread_mutex_lock(&frame_mutex);
		for (size_t i = 0; i < screen_sources.num; i++)
			obs_source_output_video(screen_sources.array[i], &frame);
		pthread_mutex_unlock(&frame_mutex);

		fit_to_canvas(width, height);
	}

	AImage_delete(image);
}

static void destroy_reader(void)
{
	if (reader) {
		AImageReader_setImageListener(reader, NULL);
		AImageReader_delete(reader);
		reader = NULL;
	}
}

ANativeWindow *android_screen_resize(int width, int height)
{
	ANativeWindow *window = NULL;

	pthread_mutex_lock(&reader_mutex);
	destroy_reader();
	last_frame_ns = 0;
	fitted_width = 0;
	fitted_height = 0;

	if (AImageReader_newWithUsage(width, height, AIMAGE_FORMAT_RGBA_8888, AHARDWAREBUFFER_USAGE_CPU_READ_OFTEN, 3,
				      &reader) == AMEDIA_OK) {
		AImageReader_ImageListener listener = {.context = NULL, .onImageAvailable = on_image};
		AImageReader_setImageListener(reader, &listener);
		AImageReader_getWindow(reader, &window);
	} else {
		blog(LOG_ERROR, "[android-capture] Failed to create a %dx%d image reader", width, height);
		reader = NULL;
	}

	pthread_mutex_unlock(&reader_mutex);
	return window;
}

static const char *screen_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("AndroidScreenCapture");
}

static void *screen_create(obs_data_t *settings, obs_source_t *source)
{
	UNUSED_PARAMETER(settings);
	bool first;

	pthread_mutex_lock(&frame_mutex);
	first = screen_sources.num == 0;
	da_push_back(screen_sources, &source);
	pthread_mutex_unlock(&frame_mutex);

	if (first)
		android_jni_video_start();

	return source;
}

static void screen_destroy(void *data)
{
	obs_source_t *source = data;
	bool last;

	pthread_mutex_lock(&frame_mutex);
	da_erase_item(screen_sources, &source);
	last = screen_sources.num == 0;
	if (last)
		da_free(screen_sources);
	pthread_mutex_unlock(&frame_mutex);

	if (last) {
		android_jni_video_stop();
		pthread_mutex_lock(&reader_mutex);
		destroy_reader();
		pthread_mutex_unlock(&reader_mutex);
	}
}

static bool request_access(obs_properties_t *properties, obs_property_t *property, void *data)
{
	UNUSED_PARAMETER(properties);
	UNUSED_PARAMETER(property);
	UNUSED_PARAMETER(data);
	android_jni_request_access();
	return false;
}

static obs_properties_t *screen_properties(void *data)
{
	UNUSED_PARAMETER(data);
	obs_properties_t *properties = obs_properties_create();
	obs_properties_add_button2(properties, "request", obs_module_text("RequestAccess"), request_access, NULL);
	return properties;
}

struct obs_source_info android_screen_info = {
	.id = "android_screen_capture",
	.type = OBS_SOURCE_TYPE_INPUT,
	.output_flags = OBS_SOURCE_ASYNC_VIDEO | OBS_SOURCE_DO_NOT_DUPLICATE,
	.get_name = screen_name,
	.create = screen_create,
	.destroy = screen_destroy,
	.get_properties = screen_properties,
	.icon_type = OBS_ICON_TYPE_DESKTOP_CAPTURE,
};
