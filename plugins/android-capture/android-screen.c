#include "android-capture.h"

#include <stdatomic.h>
#include <string.h>
#include <GLES3/gl3.h>
#include <GLES2/gl2ext.h>
#include <android/native_window_jni.h>
#include <android/surface_texture.h>
#include <android/surface_texture_jni.h>
#include <media/NdkImageReader.h>
#include <graphics/graphics.h>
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

struct gpu_state {
	jobject texture_object;
	ASurfaceTexture *texture;
	ANativeWindow *window;
	GLuint oes_texture;
	GLuint program;
	GLint matrix_location;
	GLint flip_location;
	GLint sampler_location;
	bool attached;
	int64_t last_timestamp;
	gs_texrender_t *render;
	bool has_frame;
};

static struct gpu_state gpu;
static bool gpu_active;
static volatile bool gpu_flip;
static atomic_int frame_pending;
static atomic_uint frames_signalled;
static uint64_t stats_start_ns;
static uint32_t stats_rendered;
static uint64_t stats_age_sum_ns;
static uint64_t stats_age_max_ns;
static uint32_t stats_signalled_base;

void android_screen_frame_available(void)
{
	atomic_store(&frame_pending, 1);
	atomic_fetch_add(&frames_signalled, 1);
}
static volatile int32_t frame_width;
static volatile int32_t frame_height;

static uint8_t *cpu_data;
static size_t cpu_capacity;
static uint32_t cpu_width;
static uint32_t cpu_height;
static bool cpu_dirty;
static gs_texture_t *cpu_texture;
static uint32_t cpu_texture_width;
static uint32_t cpu_texture_height;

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

	if (AImage_getPlaneData(image, 0, &data, &length) == AMEDIA_OK && data && width > 0 && height > 0) {
		size_t needed = (size_t)width * (size_t)height * 4;

		pthread_mutex_lock(&frame_mutex);
		if (needed > cpu_capacity) {
			uint8_t *grown = brealloc(cpu_data, needed);
			if (grown) {
				cpu_data = grown;
				cpu_capacity = needed;
			}
		}
		if (cpu_data && needed <= cpu_capacity) {
			for (int32_t y = 0; y < height; y++)
				memcpy(cpu_data + (size_t)y * width * 4, data + (size_t)y * stride, (size_t)width * 4);
			cpu_width = (uint32_t)width;
			cpu_height = (uint32_t)height;
			cpu_dirty = true;
			frame_width = width;
			frame_height = height;
		}
		pthread_mutex_unlock(&frame_mutex);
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

static const char *oes_vertex_source =
	"#version 300 es\n"
	"uniform mat4 u_matrix;\n"
	"uniform float u_flip;\n"
	"out vec2 v_uv;\n"
	"void main() {\n"
	"  vec2 p = vec2(float(gl_VertexID & 1), float((gl_VertexID >> 1) & 1));\n"
	"  gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);\n"
	"  vec2 uv = vec2(p.x, mix(1.0 - p.y, p.y, u_flip));\n"
	"  v_uv = (u_matrix * vec4(uv, 0.0, 1.0)).xy;\n"
	"}\n";

static const char *oes_fragment_source =
	"#version 300 es\n"
	"#extension GL_OES_EGL_image_external_essl3 : require\n"
	"precision mediump float;\n"
	"uniform samplerExternalOES u_tex;\n"
	"in vec2 v_uv;\n"
	"out vec4 o_color;\n"
	"void main() {\n"
	"  o_color = texture(u_tex, v_uv);\n"
	"}\n";

static GLuint compile_shader(GLenum type, const char *source)
{
	GLuint shader = glCreateShader(type);
	glShaderSource(shader, 1, &source, NULL);
	glCompileShader(shader);

	GLint ok = 0;
	glGetShaderiv(shader, GL_COMPILE_STATUS, &ok);
	if (!ok) {
		char log[512] = {0};
		glGetShaderInfoLog(shader, sizeof(log) - 1, NULL, log);
		blog(LOG_WARNING, "[android-capture] external texture shader failed: %s", log);
		glDeleteShader(shader);
		return 0;
	}
	return shader;
}

static bool gpu_build_program(void)
{
	GLuint vertex = compile_shader(GL_VERTEX_SHADER, oes_vertex_source);
	GLuint fragment = vertex ? compile_shader(GL_FRAGMENT_SHADER, oes_fragment_source) : 0;
	if (!vertex || !fragment) {
		if (vertex)
			glDeleteShader(vertex);
		return false;
	}

	GLuint program = glCreateProgram();
	glAttachShader(program, vertex);
	glAttachShader(program, fragment);
	glLinkProgram(program);
	glDeleteShader(vertex);
	glDeleteShader(fragment);

	GLint ok = 0;
	glGetProgramiv(program, GL_LINK_STATUS, &ok);
	if (!ok) {
		blog(LOG_WARNING, "[android-capture] external texture program failed to link");
		glDeleteProgram(program);
		return false;
	}

	gpu.program = program;
	gpu.matrix_location = glGetUniformLocation(program, "u_matrix");
	gpu.flip_location = glGetUniformLocation(program, "u_flip");
	gpu.sampler_location = glGetUniformLocation(program, "u_tex");
	return true;
}

static void gpu_release(void)
{
	if (!gpu.texture && !gpu.texture_object && !gpu.program && !gpu.render)
		return;

	if (gpu.render) {
		gs_texrender_destroy(gpu.render);
		gpu.render = NULL;
	}

	if (gpu.attached && gpu.texture) {
		ASurfaceTexture_detachFromGLContext(gpu.texture);
		gpu.attached = false;
	}

	if (gpu.oes_texture) {
		glDeleteTextures(1, &gpu.oes_texture);
		gpu.oes_texture = 0;
	}

	if (gpu.program) {
		glDeleteProgram(gpu.program);
		gpu.program = 0;
	}

	if (gpu.window) {
		ANativeWindow_release(gpu.window);
		gpu.window = NULL;
	}

	if (gpu.texture) {
		ASurfaceTexture_release(gpu.texture);
		gpu.texture = NULL;
	}

	if (gpu.texture_object) {
		bool attached = false;
		JNIEnv *env = android_jni_env(&attached);
		if (env)
			(*env)->DeleteGlobalRef(env, gpu.texture_object);
		android_jni_env_release(attached);
		gpu.texture_object = NULL;
	}

	gpu.last_timestamp = 0;
	gpu.has_frame = false;
	gpu_active = false;
}

static bool gpu_create(JNIEnv *env, int width, int height)
{
	jobject local = android_jni_create_texture(env, width, height);
	if (!local)
		return false;

	gpu.texture_object = (*env)->NewGlobalRef(env, local);
	gpu.texture = ASurfaceTexture_fromSurfaceTexture(env, local);
	(*env)->DeleteLocalRef(env, local);

	if (!gpu.texture) {
		gpu_release();
		return false;
	}

	gpu.window = ASurfaceTexture_acquireANativeWindow(gpu.texture);
	if (!gpu.window) {
		gpu_release();
		return false;
	}

	if (!gpu_build_program()) {
		gpu_release();
		return false;
	}

	gpu_active = true;
	return true;
}

static bool gpu_attach(void)
{
	if (gpu.attached)
		return true;

	if (!gpu.oes_texture) {
		glGenTextures(1, &gpu.oes_texture);
		glBindTexture(GL_TEXTURE_EXTERNAL_OES, gpu.oes_texture);
		glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
		glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
		glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
		glTexParameteri(GL_TEXTURE_EXTERNAL_OES, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
		glBindTexture(GL_TEXTURE_EXTERNAL_OES, 0);
	}

	if (ASurfaceTexture_attachToGLContext(gpu.texture, gpu.oes_texture) != 0)
		return false;

	gpu.attached = true;
	return true;
}

static void gpu_draw_external(int32_t width, int32_t height)
{
	float matrix[16];
	ASurfaceTexture_getTransformMatrix(gpu.texture, matrix);

	GLint previous_program = 0;
	GLint previous_vao = 0;
	GLint previous_active = 0;
	GLint previous_binding = 0;
	GLboolean blend = glIsEnabled(GL_BLEND);
	GLboolean depth = glIsEnabled(GL_DEPTH_TEST);
	GLboolean cull = glIsEnabled(GL_CULL_FACE);
	GLboolean scissor = glIsEnabled(GL_SCISSOR_TEST);
	GLboolean stencil = glIsEnabled(GL_STENCIL_TEST);
	GLboolean mask[4];

	glGetIntegerv(GL_CURRENT_PROGRAM, &previous_program);
	glGetIntegerv(GL_VERTEX_ARRAY_BINDING, &previous_vao);
	glGetIntegerv(GL_ACTIVE_TEXTURE, &previous_active);
	glGetBooleanv(GL_COLOR_WRITEMASK, mask);

	glActiveTexture(GL_TEXTURE0);
	glGetIntegerv(GL_TEXTURE_BINDING_EXTERNAL_OES, &previous_binding);

	glDisable(GL_BLEND);
	glDisable(GL_DEPTH_TEST);
	glDisable(GL_CULL_FACE);
	glDisable(GL_SCISSOR_TEST);
	glDisable(GL_STENCIL_TEST);
	glColorMask(GL_TRUE, GL_TRUE, GL_TRUE, GL_TRUE);

	glViewport(0, 0, width, height);
	glBindVertexArray(0);
	glUseProgram(gpu.program);
	glBindTexture(GL_TEXTURE_EXTERNAL_OES, gpu.oes_texture);
	glUniform1i(gpu.sampler_location, 0);
	glUniformMatrix4fv(gpu.matrix_location, 1, GL_FALSE, matrix);
	glUniform1f(gpu.flip_location, gpu_flip ? 1.0f : 0.0f);
	glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);

	glBindTexture(GL_TEXTURE_EXTERNAL_OES, (GLuint)previous_binding);
	glActiveTexture((GLenum)previous_active);
	glUseProgram((GLuint)previous_program);
	glBindVertexArray((GLuint)previous_vao);
	glColorMask(mask[0], mask[1], mask[2], mask[3]);

	if (blend)
		glEnable(GL_BLEND);
	if (depth)
		glEnable(GL_DEPTH_TEST);
	if (cull)
		glEnable(GL_CULL_FACE);
	if (scissor)
		glEnable(GL_SCISSOR_TEST);
	if (stencil)
		glEnable(GL_STENCIL_TEST);
}

static void gpu_update(void)
{
	if (!gpu_active || !gpu.texture)
		return;

	if (!gpu_attach())
		return;

	if (gpu.has_frame && !atomic_exchange(&frame_pending, 0))
		return;
	atomic_store(&frame_pending, 0);

	if (ASurfaceTexture_updateTexImage(gpu.texture) != 0) {
		ASurfaceTexture_detachFromGLContext(gpu.texture);
		gpu.attached = false;
		if (gpu.oes_texture) {
			glDeleteTextures(1, &gpu.oes_texture);
			gpu.oes_texture = 0;
		}
		return;
	}

	int64_t timestamp = ASurfaceTexture_getTimestamp(gpu.texture);
	if (!timestamp || (timestamp == gpu.last_timestamp && gpu.has_frame))
		return;

	const uint64_t now_ns = os_gettime_ns();
	const uint64_t captured_ns = (uint64_t)timestamp;
	const uint64_t age_ns = now_ns > captured_ns ? now_ns - captured_ns : 0;
	stats_rendered++;
	stats_age_sum_ns += age_ns;
	if (age_ns > stats_age_max_ns)
		stats_age_max_ns = age_ns;
	if (!stats_start_ns) {
		stats_start_ns = now_ns;
		stats_signalled_base = atomic_load(&frames_signalled);
	} else if (now_ns - stats_start_ns >= 10000000000ULL) {
		uint32_t signalled = atomic_load(&frames_signalled) - stats_signalled_base;
		blog(LOG_INFO,
		     "[android-capture] screen: %u frames produced, %u rendered, capture age avg %llu ms max %llu ms",
		     signalled, stats_rendered,
		     (unsigned long long)(stats_rendered ? stats_age_sum_ns / stats_rendered / 1000000ULL : 0),
		     (unsigned long long)(stats_age_max_ns / 1000000ULL));
		stats_start_ns = now_ns;
		stats_signalled_base = atomic_load(&frames_signalled);
		stats_rendered = 0;
		stats_age_sum_ns = 0;
		stats_age_max_ns = 0;
	}

	int32_t width = frame_width;
	int32_t height = frame_height;
	if (width <= 0 || height <= 0)
		return;

	if (!gpu.render)
		gpu.render = gs_texrender_create(GS_RGBA, GS_ZS_NONE);
	if (!gpu.render)
		return;

	gs_texrender_reset(gpu.render);
	if (gs_texrender_begin(gpu.render, (uint32_t)width, (uint32_t)height)) {
		gpu_draw_external(width, height);
		gs_texrender_end(gpu.render);
		gpu.last_timestamp = timestamp;
		gpu.has_frame = true;
	}
}

static void cpu_update(void)
{
	pthread_mutex_lock(&frame_mutex);
	if (cpu_dirty && cpu_data && cpu_width && cpu_height) {
		if (!cpu_texture || cpu_texture_width != cpu_width || cpu_texture_height != cpu_height) {
			if (cpu_texture)
				gs_texture_destroy(cpu_texture);
			const uint8_t *planes[1] = {cpu_data};
			cpu_texture = gs_texture_create(cpu_width, cpu_height, GS_RGBA, 1, planes, GS_DYNAMIC);
			cpu_texture_width = cpu_width;
			cpu_texture_height = cpu_height;
		} else {
			gs_texture_set_image(cpu_texture, cpu_data, cpu_width * 4, false);
		}
		cpu_dirty = false;
	}
	pthread_mutex_unlock(&frame_mutex);
}

ANativeWindow *android_screen_resize(JNIEnv *env, int width, int height)
{
	ANativeWindow *window = NULL;

	obs_enter_graphics();
	pthread_mutex_lock(&reader_mutex);

	pthread_mutex_lock(&frame_mutex);
	gpu_release();
	if (cpu_texture) {
		gs_texture_destroy(cpu_texture);
		cpu_texture = NULL;
	}
	cpu_dirty = false;
	cpu_width = 0;
	cpu_height = 0;
	frame_width = width;
	frame_height = height;
	pthread_mutex_unlock(&frame_mutex);

	destroy_reader();
	last_frame_ns = 0;
	fitted_width = 0;
	fitted_height = 0;

	pthread_mutex_lock(&frame_mutex);
	bool use_gpu = gpu_create(env, width, height);
	pthread_mutex_unlock(&frame_mutex);

	if (use_gpu) {
		window = gpu.window;
		blog(LOG_INFO, "[android-capture] screen capture using GPU SurfaceTexture path (%dx%d)", width, height);
	} else {
		blog(LOG_WARNING, "[android-capture] GPU SurfaceTexture path unavailable, using the image reader fallback");

		if (AImageReader_newWithUsage(width, height, AIMAGE_FORMAT_RGBA_8888, AHARDWAREBUFFER_USAGE_CPU_READ_OFTEN,
					      3, &reader) == AMEDIA_OK) {
			AImageReader_ImageListener listener = {.context = NULL, .onImageAvailable = on_image};
			AImageReader_setImageListener(reader, &listener);
			AImageReader_getWindow(reader, &window);
		} else {
			blog(LOG_ERROR, "[android-capture] Failed to create a %dx%d image reader", width, height);
			reader = NULL;
		}
	}

	pthread_mutex_unlock(&reader_mutex);
	obs_leave_graphics();

	fit_to_canvas(width, height);
	return window;
}

static const char *screen_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("AndroidScreenCapture");
}

static void screen_update(void *data, obs_data_t *settings)
{
	UNUSED_PARAMETER(data);
	gpu_flip = obs_data_get_bool(settings, "flip_y");
}

static uint32_t screen_width(void *data)
{
	UNUSED_PARAMETER(data);
	int32_t width = frame_width;
	return width > 0 ? (uint32_t)width : 0;
}

static uint32_t screen_height(void *data)
{
	UNUSED_PARAMETER(data);
	int32_t height = frame_height;
	return height > 0 ? (uint32_t)height : 0;
}

static void screen_render(void *data, gs_effect_t *effect)
{
	UNUSED_PARAMETER(data);
	UNUSED_PARAMETER(effect);

	pthread_mutex_lock(&frame_mutex);
	bool use_gpu = gpu_active;
	pthread_mutex_unlock(&frame_mutex);

	gs_texture_t *texture = NULL;

	if (use_gpu) {
		pthread_mutex_lock(&frame_mutex);
		gpu_update();
		if (gpu.render && gpu.has_frame)
			texture = gs_texrender_get_texture(gpu.render);
		pthread_mutex_unlock(&frame_mutex);
	} else {
		cpu_update();
		texture = cpu_texture;
	}

	if (!texture)
		return;

	gs_effect_t *base = obs_get_base_effect(OBS_EFFECT_DEFAULT);
	gs_eparam_t *image = gs_effect_get_param_by_name(base, "image");

	const bool previous = gs_framebuffer_srgb_enabled();
	gs_enable_framebuffer_srgb(true);
	gs_blend_state_push();
	gs_blend_function(GS_BLEND_ONE, GS_BLEND_INVSRCALPHA);
	gs_effect_set_texture_srgb(image, texture);

	while (gs_effect_loop(base, "Draw"))
		gs_draw_sprite(texture, 0, gs_texture_get_width(texture), gs_texture_get_height(texture));

	gs_blend_state_pop();
	gs_enable_framebuffer_srgb(previous);
}

static void screen_defaults(obs_data_t *settings)
{
	obs_data_set_default_bool(settings, "flip_y", false);
}

static void *screen_create(obs_data_t *settings, obs_source_t *source)
{
	screen_update(source, settings);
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
		obs_enter_graphics();
		pthread_mutex_lock(&reader_mutex);
		destroy_reader();
		pthread_mutex_lock(&frame_mutex);
		gpu_release();
		if (cpu_texture) {
			gs_texture_destroy(cpu_texture);
			cpu_texture = NULL;
		}
		cpu_dirty = false;
		frame_width = 0;
		frame_height = 0;
		pthread_mutex_unlock(&frame_mutex);
		pthread_mutex_unlock(&reader_mutex);
		obs_leave_graphics();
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
	obs_properties_add_bool(properties, "flip_y", obs_module_text("FlipVertically"));
	return properties;
}

struct obs_source_info android_screen_info = {
	.id = "android_screen_capture",
	.type = OBS_SOURCE_TYPE_INPUT,
	.output_flags = OBS_SOURCE_VIDEO | OBS_SOURCE_CUSTOM_DRAW | OBS_SOURCE_DO_NOT_DUPLICATE,
	.get_name = screen_name,
	.create = screen_create,
	.destroy = screen_destroy,
	.update = screen_update,
	.get_defaults = screen_defaults,
	.get_width = screen_width,
	.get_height = screen_height,
	.video_render = screen_render,
	.get_properties = screen_properties,
	.icon_type = OBS_ICON_TYPE_DESKTOP_CAPTURE,
};
