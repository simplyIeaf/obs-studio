#include "android-capture.h"

#include <util/darray.h>
#include <util/dstr.h>
#include <util/platform.h>
#include <util/threading.h>

#define DEFAULT_URL "https://obsproject.com/browser-source"
#define DEFAULT_CSS "body { background-color: rgba(0, 0, 0, 0); margin: 0px auto; overflow: hidden; }"

struct android_browser {
	obs_source_t *source;
	int64_t id;
};

static pthread_mutex_t browsers_mutex = PTHREAD_MUTEX_INITIALIZER;
static DARRAY(struct android_browser *) browsers;
static int64_t next_id = 1;
static uint8_t *scratch;
static size_t scratch_size;

void android_browser_frame(int64_t id, const uint8_t *data, uint32_t width, uint32_t height)
{
	size_t size = (size_t)width * height * 4;

	pthread_mutex_lock(&browsers_mutex);

	struct android_browser *browser = NULL;
	for (size_t i = 0; i < browsers.num; i++) {
		if (browsers.array[i]->id == id) {
			browser = browsers.array[i];
			break;
		}
	}

	if (browser && size) {
		if (size > scratch_size) {
			scratch = brealloc(scratch, size);
			scratch_size = size;
		}

		for (size_t i = 0; i < size; i += 4) {
			uint32_t alpha = data[i + 3];

			if (alpha == 255) {
				scratch[i] = data[i];
				scratch[i + 1] = data[i + 1];
				scratch[i + 2] = data[i + 2];
			} else if (alpha == 0) {
				scratch[i] = 0;
				scratch[i + 1] = 0;
				scratch[i + 2] = 0;
			} else {
				for (size_t c = 0; c < 3; c++) {
					uint32_t value = (data[i + c] * 255 + alpha / 2) / alpha;
					scratch[i + c] = value > 255 ? 255 : (uint8_t)value;
				}
			}
			scratch[i + 3] = (uint8_t)alpha;
		}

		struct obs_source_frame frame = {
			.data[0] = scratch,
			.linesize[0] = width * 4,
			.width = width,
			.height = height,
			.format = VIDEO_FORMAT_RGBA,
			.timestamp = os_gettime_ns(),
			.full_range = true,
		};
		obs_source_output_video(browser->source, &frame);
	}

	pthread_mutex_unlock(&browsers_mutex);
}

static const char *browser_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("BrowserSource");
}

static int browser_fps(obs_data_t *settings)
{
	if (obs_data_get_bool(settings, "fps_custom")) {
		int fps = (int)obs_data_get_int(settings, "fps");
		return fps < 1 ? 1 : (fps > 60 ? 60 : fps);
	}

	struct obs_video_info ovi;
	if (obs_get_video_info(&ovi) && ovi.fps_den) {
		int fps = (int)((ovi.fps_num + ovi.fps_den / 2) / ovi.fps_den);
		return fps < 1 ? 1 : (fps > 60 ? 60 : fps);
	}

	return 30;
}

static void browser_parameters(obs_data_t *settings, struct dstr *url, int *width, int *height, int *fps,
			       const char **css, bool *shutdown)
{
	if (obs_data_get_bool(settings, "is_local_file")) {
		const char *path = obs_data_get_string(settings, "local_file");
		dstr_copy(url, "file://");
		dstr_cat(url, path);
	} else {
		dstr_copy(url, obs_data_get_string(settings, "url"));
	}

	*width = (int)obs_data_get_int(settings, "width");
	*height = (int)obs_data_get_int(settings, "height");
	if (*width < 1)
		*width = 800;
	if (*height < 1)
		*height = 600;
	if (*width > 4096)
		*width = 4096;
	if (*height > 4096)
		*height = 4096;

	*fps = browser_fps(settings);
	*css = obs_data_get_string(settings, "css");
	*shutdown = obs_data_get_bool(settings, "shutdown");
}

static void *browser_create(obs_data_t *settings, obs_source_t *source)
{
	struct android_browser *browser = bzalloc(sizeof(*browser));
	browser->source = source;

	pthread_mutex_lock(&browsers_mutex);
	browser->id = next_id++;
	da_push_back(browsers, &browser);
	pthread_mutex_unlock(&browsers_mutex);

	struct dstr url = {0};
	const char *css;
	int width, height, fps;
	bool shutdown;
	browser_parameters(settings, &url, &width, &height, &fps, &css, &shutdown);
	android_jni_browser_apply(true, browser->id, url.array ? url.array : "", css, width, height, fps, shutdown);
	dstr_free(&url);

	return browser;
}

static void browser_update(void *data, obs_data_t *settings)
{
	struct android_browser *browser = data;
	struct dstr url = {0};
	const char *css;
	int width, height, fps;
	bool shutdown;

	browser_parameters(settings, &url, &width, &height, &fps, &css, &shutdown);
	android_jni_browser_apply(false, browser->id, url.array ? url.array : "", css, width, height, fps, shutdown);
	dstr_free(&url);
}

static void browser_destroy(void *data)
{
	struct android_browser *browser = data;

	pthread_mutex_lock(&browsers_mutex);
	da_erase_item(browsers, &browser);
	pthread_mutex_unlock(&browsers_mutex);

	android_jni_browser_destroy(browser->id);
	bfree(browser);
}

static void browser_show(void *data)
{
	struct android_browser *browser = data;
	android_jni_browser_visible(browser->id, true);
}

static void browser_hide(void *data)
{
	struct android_browser *browser = data;
	android_jni_browser_visible(browser->id, false);
}

static void browser_activate(void *data)
{
	struct android_browser *browser = data;
	obs_data_t *settings = obs_source_get_settings(browser->source);

	if (obs_data_get_bool(settings, "restart_when_active"))
		android_jni_browser_refresh(browser->id);

	obs_data_release(settings);
}

static void browser_mouse_click(void *data, const struct obs_mouse_event *event, int32_t type, bool mouse_up,
				uint32_t click_count)
{
	struct android_browser *browser = data;
	android_jni_browser_input(browser->id, 0, event->x, event->y, type, (mouse_up ? 1 : 0) | ((int)click_count << 1),
				  NULL);
}

static void browser_mouse_move(void *data, const struct obs_mouse_event *event, bool mouse_leave)
{
	struct android_browser *browser = data;
	android_jni_browser_input(browser->id, 1, event->x, event->y, mouse_leave ? 1 : 0, 0, NULL);
}

static void browser_mouse_wheel(void *data, const struct obs_mouse_event *event, int x_delta, int y_delta)
{
	struct android_browser *browser = data;
	android_jni_browser_input(browser->id, 2, event->x, event->y, x_delta, y_delta, NULL);
}

static void browser_key_click(void *data, const struct obs_key_event *event, bool key_up)
{
	struct android_browser *browser = data;
	android_jni_browser_input(browser->id, 3, key_up ? 1 : 0, 0, 0, 0, event->text);
}

static void browser_focus(void *data, bool focus)
{
	struct android_browser *browser = data;
	android_jni_browser_input(browser->id, 4, focus ? 1 : 0, 0, 0, 0, NULL);
}

static void browser_defaults(obs_data_t *settings)
{
	obs_data_set_default_string(settings, "url", DEFAULT_URL);
	obs_data_set_default_int(settings, "width", 800);
	obs_data_set_default_int(settings, "height", 600);
	obs_data_set_default_bool(settings, "fps_custom", false);
	obs_data_set_default_int(settings, "fps", 30);
	obs_data_set_default_bool(settings, "shutdown", false);
	obs_data_set_default_bool(settings, "restart_when_active", false);
	obs_data_set_default_string(settings, "css", DEFAULT_CSS);
}

static bool local_file_changed(obs_properties_t *properties, obs_property_t *property, obs_data_t *settings)
{
	UNUSED_PARAMETER(property);
	bool local = obs_data_get_bool(settings, "is_local_file");

	obs_property_set_visible(obs_properties_get(properties, "url"), !local);
	obs_property_set_visible(obs_properties_get(properties, "local_file"), local);
	return true;
}

static bool refresh_clicked(obs_properties_t *properties, obs_property_t *property, void *data)
{
	UNUSED_PARAMETER(properties);
	UNUSED_PARAMETER(property);
	struct android_browser *browser = data;
	android_jni_browser_refresh(browser->id);
	return false;
}

static obs_properties_t *browser_properties(void *data)
{
	obs_properties_t *properties = obs_properties_create();

	obs_property_t *local = obs_properties_add_bool(properties, "is_local_file", obs_module_text("LocalFile"));
	obs_property_set_modified_callback(local, local_file_changed);

	obs_properties_add_text(properties, "url", "URL", OBS_TEXT_DEFAULT);
	obs_properties_add_path(properties, "local_file", obs_module_text("LocalFile"), OBS_PATH_FILE, "*.*", NULL);

	obs_properties_add_int(properties, "width", obs_module_text("Width"), 1, 4096, 1);
	obs_properties_add_int(properties, "height", obs_module_text("Height"), 1, 4096, 1);
	obs_properties_add_bool(properties, "fps_custom", obs_module_text("CustomFrameRate"));
	obs_properties_add_int(properties, "fps", "FPS", 1, 60, 1);
	obs_properties_add_text(properties, "css", obs_module_text("CustomCSS"), OBS_TEXT_MULTILINE);
	obs_properties_add_bool(properties, "shutdown", obs_module_text("ShutdownHidden"));
	obs_properties_add_bool(properties, "restart_when_active", obs_module_text("RestartWhenActive"));
	obs_properties_add_button(properties, "refresh", obs_module_text("RefreshPage"), refresh_clicked);

	if (data) {
		obs_data_t *settings = obs_source_get_settings(((struct android_browser *)data)->source);
		bool is_local = obs_data_get_bool(settings, "is_local_file");
		obs_property_set_visible(obs_properties_get(properties, "url"), !is_local);
		obs_property_set_visible(obs_properties_get(properties, "local_file"), is_local);
		obs_data_release(settings);
	} else {
		obs_property_set_visible(obs_properties_get(properties, "local_file"), false);
	}

	return properties;
}

struct obs_source_info android_browser_info = {
	.id = "browser_source",
	.type = OBS_SOURCE_TYPE_INPUT,
	.output_flags = OBS_SOURCE_ASYNC_VIDEO | OBS_SOURCE_INTERACTION | OBS_SOURCE_DO_NOT_DUPLICATE,
	.get_name = browser_name,
	.create = browser_create,
	.destroy = browser_destroy,
	.update = browser_update,
	.show = browser_show,
	.hide = browser_hide,
	.activate = browser_activate,
	.mouse_click = browser_mouse_click,
	.mouse_move = browser_mouse_move,
	.mouse_wheel = browser_mouse_wheel,
	.key_click = browser_key_click,
	.focus = browser_focus,
	.get_defaults = browser_defaults,
	.get_properties = browser_properties,
	.icon_type = OBS_ICON_TYPE_BROWSER,
};
