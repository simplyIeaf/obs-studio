#include <pthread.h>
#include "android-capture.h"

#include <errno.h>
#include <string.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl3.h>
#include <GLES3/gl31.h>
#include <android/native_window.h>
#include <media/NdkMediaCodec.h>
#include <media/NdkMediaFormat.h>
#include <util/darray.h>
#include <util/platform.h>

#define COLOR_I420 19
#define COLOR_NV12 21
#define COLOR_SURFACE 0x7F000789

#define BITRATE_VBR 1
#define BITRATE_CBR 2

#define PROFILE_AVC_BASELINE 1
#define PROFILE_AVC_MAIN 2
#define PROFILE_AVC_HIGH 8
#define PROFILE_HEVC_MAIN 1

#define FLAG_KEY_FRAME 1
#define FLAG_CODEC_CONFIG 2

#define INFO_FORMAT_CHANGED -2

#define INPUT_TIMEOUT_US 50000
#define OUTPUT_TIMEOUT_MIN_US 4000
#define OUTPUT_TIMEOUT_MAX_US 16000

#define MIME_AVC "video/avc"
#define MIME_HEVC "video/hevc"

typedef EGLBoolean (*present_time_fn)(EGLDisplay, EGLSurface, EGLnsecsANDROID);

struct android_encoder {
	uint32_t guard_skips;
	uint64_t stat_start_ns;
	uint32_t stat_frames;
	uint32_t stat_skipped;
	uint64_t stat_max_swap_ns;
	uint64_t stat_sum_swap_ns;
	obs_encoder_t *encoder;
	AMediaCodec *codec;
	bool surface_mode;
	video_t *video;
	ANativeWindow *window;
	EGLDisplay display;
	EGLConfig egl_config;
	EGLContext context;
	EGLSurface surface;
	present_time_fn present_time;
	GLuint program;
	GLuint vao;
	GLuint vbo;
	GLuint sampler;
	GLuint srgb_texture;
	bool srgb;
	volatile bool armed;
	volatile bool failed;
	volatile uint64_t first_us;
	volatile uint64_t last_output_us;
	volatile uint64_t last_encode_ns;
	bool swap_nonblocking;
	uint64_t frame_us;
	int64_t last_pts;
	DARRAY(uint8_t) header;
	DARRAY(uint8_t) packet;
	int color_format;
	int width;
	int height;
	int stride;
	int slice_height;
	int64_t output_timeout_us;
};

struct encoder_config {
	const char *mime;
	int width;
	int height;
	uint32_t fps_num;
	uint32_t fps_den;
	int bitrate;
	int bitrate_mode;
	int profile;
	int keyint;
	int color_format;
	int color_standard;
	int color_range;
	bool surface;
	ANativeWindow *window;
};

static bool codec_is_hardware(AMediaCodec *codec)
{
	char *name = NULL;
	bool hardware = false;

	if (AMediaCodec_getName(codec, &name) != AMEDIA_OK || !name)
		return false;

	hardware = strncmp(name, "c2.android.", 11) != 0 && strncmp(name, "OMX.google.", 11) != 0;
	AMediaCodec_releaseName(codec, name);
	return hardware;
}

static int rounded_fps(const struct encoder_config *config)
{
	int fps = (int)((config->fps_num + config->fps_den / 2) / config->fps_den);
	return fps > 0 ? fps : 30;
}

static int select_level(const struct encoder_config *config)
{
	const bool hevc = strcmp(config->mime, MIME_HEVC) == 0;
	const int fps = rounded_fps(config);

	if (hevc) {
		const int64_t rate = (int64_t)config->width * config->height * fps;
		if (rate <= 133693440)
			return 0x1000;
		if (rate <= 267386880)
			return 0x4000;
		if (rate <= 534773760)
			return 0x10000;
		return 0x40000;
	}

	const int64_t rate = (int64_t)((config->width + 15) / 16) * ((config->height + 15) / 16) * fps;
	if (rate <= 245760)
		return 0x1000;
	if (rate <= 522240)
		return 0x2000;
	if (rate <= 983040)
		return 0x8000;
	return 0x10000;
}

static const char *const avc_candidates[] = {
	"c2.qti.avc.encoder",       "c2.exynos.h264.encoder", "c2.mtk.avc.encoder",
	"c2.hisi.avc.encoder",      "c2.unisoc.avc.encoder",  "OMX.qcom.video.encoder.avc",
	"OMX.Exynos.AVC.Encoder",   "OMX.MTK.VIDEO.ENCODER.AVC", "OMX.hisi.video.encoder.avc",
};

static const char *const hevc_candidates[] = {
	"c2.qti.hevc.encoder",      "c2.exynos.hevc.encoder", "c2.mtk.hevc.encoder",
	"c2.hisi.hevc.encoder",     "c2.unisoc.hevc.encoder", "OMX.qcom.video.encoder.hevc",
	"OMX.Exynos.HEVC.Encoder",  "OMX.MTK.VIDEO.ENCODER.HEVC", "OMX.hisi.video.encoder.hevc",
};

static AMediaCodec *configure_codec(AMediaCodec *codec, struct encoder_config *config, int tier);

static AMediaCodec *start_codec(struct encoder_config *config, int tier)
{
	const bool hevc = strcmp(config->mime, MIME_HEVC) == 0;
	const char *const *names = hevc ? hevc_candidates : avc_candidates;
	const size_t count = hevc ? sizeof(hevc_candidates) / sizeof(hevc_candidates[0])
				  : sizeof(avc_candidates) / sizeof(avc_candidates[0]);

	for (size_t i = 0; i < count; i++) {
		AMediaCodec *named = AMediaCodec_createCodecByName(names[i]);
		if (!named)
			continue;

		AMediaCodec *started = configure_codec(named, config, tier);
		if (started)
			return started;
	}

	AMediaCodec *codec = AMediaCodec_createEncoderByType(config->mime);
	if (!codec)
		return NULL;

	if (!codec_is_hardware(codec)) {
		static bool warned;
		if (!warned) {
			warned = true;
			blog(LOG_WARNING,
			     "[android-capture] The default %s encoder is a software codec and no hardware codec "
			     "could be opened; refusing to fall back silently to software encoding",
			     config->mime);
		}
		AMediaCodec_delete(codec);
		return NULL;
	}

	return configure_codec(codec, config, tier);
}

static AMediaCodec *configure_codec(AMediaCodec *codec, struct encoder_config *config, int tier)
{
	if (!codec_is_hardware(codec)) {
		AMediaCodec_delete(codec);
		return NULL;
	}

	AMediaFormat *format = AMediaFormat_new();
	AMediaFormat_setString(format, "mime", config->mime);
	AMediaFormat_setInt32(format, "width", config->width);
	AMediaFormat_setInt32(format, "height", config->height);
	AMediaFormat_setInt32(format, "color-format", config->surface ? COLOR_SURFACE : config->color_format);
	AMediaFormat_setInt32(format, "bitrate", config->bitrate);
	AMediaFormat_setInt32(format, "frame-rate", rounded_fps(config));
	AMediaFormat_setInt32(format, "i-frame-interval", config->keyint);
	AMediaFormat_setInt32(format, "max-bframes", 0);
	AMediaFormat_setInt32(format, "color-standard", config->color_standard);
	AMediaFormat_setInt32(format, "color-range", config->color_range);
	AMediaFormat_setInt32(format, "color-transfer", 3);
	AMediaFormat_setInt32(format, "priority", 0);
	AMediaFormat_setInt32(format, "operating-rate", rounded_fps(config));
	AMediaFormat_setInt32(format, "low-latency", 1);
	AMediaFormat_setInt32(format, "latency", 1);

	if (tier <= 1) {
		AMediaFormat_setInt32(format, "bitrate-mode", config->bitrate_mode);
		AMediaFormat_setInt32(format, "profile", config->profile);
	}

	if (tier == 0)
		AMediaFormat_setInt32(format, "level", select_level(config));

	media_status_t status =
		AMediaCodec_configure(codec, format, NULL, NULL, AMEDIACODEC_CONFIGURE_FLAG_ENCODE);
	AMediaFormat_delete(format);

	if (status == AMEDIA_OK && config->surface)
		status = AMediaCodec_createInputSurface(codec, &config->window);

	if (status == AMEDIA_OK)
		status = AMediaCodec_start(codec);

	if (status != AMEDIA_OK && config->window) {
		ANativeWindow_release(config->window);
		config->window = NULL;
	}

	if (status != AMEDIA_OK) {
		AMediaCodec_delete(codec);
		return NULL;
	}

	return codec;
}

static AMediaCodec *open_surface_codec(struct encoder_config *config)
{
	config->surface = true;
	config->color_format = COLOR_NV12;

	for (int tier = 0; tier < 3; tier++) {
		AMediaCodec *codec = start_codec(config, tier);
		if (codec)
			return codec;
	}

	config->surface = false;
	return NULL;
}

static AMediaCodec *open_codec(struct encoder_config *config)
{
	static const int formats[] = {COLOR_NV12, COLOR_I420};

	for (size_t i = 0; i < 2; i++) {
		config->color_format = formats[i];

		for (int tier = 0; tier < 3; tier++) {
			AMediaCodec *codec = start_codec(config, tier);
			if (codec)
				return codec;
		}
	}

	return NULL;
}

static bool probe(const char *mime, int profile)
{
	struct encoder_config config = {
		.mime = mime,
		.width = 1280,
		.height = 720,
		.fps_num = 30,
		.fps_den = 1,
		.bitrate = 4000000,
		.bitrate_mode = BITRATE_CBR,
		.profile = profile,
		.keyint = 2,
		.color_standard = 1,
		.color_range = 2,
	};

	AMediaCodec *codec = open_codec(&config);
	if (!codec)
		return false;

	char *name = NULL;
	if (AMediaCodec_getName(codec, &name) == AMEDIA_OK && name) {
		blog(LOG_INFO, "[android-capture] Hardware encoder for %s: %s", mime, name);
		AMediaCodec_releaseName(codec, name);
	}

	AMediaCodec_stop(codec);
	AMediaCodec_delete(codec);
	return true;
}

static const char *h264_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("Encoder.H264");
}

static const char *hevc_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("Encoder.HEVC");
}

static void read_layout(struct android_encoder *enc)
{
	enc->stride = enc->width;
	enc->slice_height = enc->height;

	AMediaFormat *format = AMediaCodec_getInputFormat(enc->codec);
	if (!format)
		return;

	int32_t value = 0;
	if (AMediaFormat_getInt32(format, "stride", &value) && value >= enc->width)
		enc->stride = value;
	if (AMediaFormat_getInt32(format, "slice-height", &value) && value >= enc->height)
		enc->slice_height = value;

	AMediaFormat_delete(format);
}

static const char *const vertex_source = "#version 300 es\n"
					 "layout(location = 0) in vec2 position;\n"
					 "out vec2 coordinate;\n"
					 "void main() {\n"
					 "  gl_Position = vec4(position, 0.0, 1.0);\n"
					 "  coordinate = vec2(position.x * 0.5 + 0.5, 0.5 - position.y * 0.5);\n"
					 "}\n";

static const char *const fragment_source = "#version 300 es\n"
					   "precision mediump float;\n"
					   "uniform sampler2D image;\n"
					   "uniform float srgb;\n"
					   "in vec2 coordinate;\n"
					   "out vec4 color;\n"
					   "void main() {\n"
					   "  vec3 c = texture(image, coordinate).rgb;\n"
					   "  if (srgb > 0.5)\n"
					   "    c = mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(0.0031308, c));\n"
					   "  color = vec4(c, 1.0);\n"
					   "}\n";

static bool texture_is_srgb(GLuint texture)
{
	GLint format = 0;

	while (glGetError() != GL_NO_ERROR)
		;

	glBindTexture(GL_TEXTURE_2D, texture);
	glGetTexLevelParameteriv(GL_TEXTURE_2D, 0, GL_TEXTURE_INTERNAL_FORMAT, &format);
	if (glGetError() != GL_NO_ERROR)
		format = 0;
	glBindTexture(GL_TEXTURE_2D, 0);

	return format == GL_SRGB8_ALPHA8;
}

static GLuint compile_shader(GLenum type, const char *source)
{
	GLuint shader = glCreateShader(type);
	glShaderSource(shader, 1, &source, NULL);
	glCompileShader(shader);

	GLint status = 0;
	glGetShaderiv(shader, GL_COMPILE_STATUS, &status);
	if (!status) {
		glDeleteShader(shader);
		return 0;
	}

	return shader;
}

static bool create_gl_objects(struct android_encoder *enc)
{
	static const GLfloat quad[] = {-1.0f, -1.0f, 1.0f, -1.0f, -1.0f, 1.0f, 1.0f, 1.0f};

	GLuint vertex = compile_shader(GL_VERTEX_SHADER, vertex_source);
	GLuint fragment = compile_shader(GL_FRAGMENT_SHADER, fragment_source);
	if (!vertex || !fragment) {
		if (vertex)
			glDeleteShader(vertex);
		if (fragment)
			glDeleteShader(fragment);
		return false;
	}

	enc->program = glCreateProgram();
	glAttachShader(enc->program, vertex);
	glAttachShader(enc->program, fragment);
	glLinkProgram(enc->program);
	glDeleteShader(vertex);
	glDeleteShader(fragment);

	GLint status = 0;
	glGetProgramiv(enc->program, GL_LINK_STATUS, &status);
	if (!status)
		return false;

	glGenVertexArrays(1, &enc->vao);
	glBindVertexArray(enc->vao);
	glGenBuffers(1, &enc->vbo);
	glBindBuffer(GL_ARRAY_BUFFER, enc->vbo);
	glBufferData(GL_ARRAY_BUFFER, sizeof(quad), quad, GL_STATIC_DRAW);
	glEnableVertexAttribArray(0);
	glVertexAttribPointer(0, 2, GL_FLOAT, GL_FALSE, 0, NULL);

	glGenSamplers(1, &enc->sampler);
	glSamplerParameteri(enc->sampler, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
	glSamplerParameteri(enc->sampler, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
	glSamplerParameteri(enc->sampler, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
	glSamplerParameteri(enc->sampler, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);

	glUseProgram(enc->program);
	glUniform1i(glGetUniformLocation(enc->program, "image"), 0);

	return glGetError() == GL_NO_ERROR;
}

static bool open_egl_surface(struct android_encoder *enc)
{
	static const EGLint config_attributes[] = {EGL_RENDERABLE_TYPE,
						   EGL_OPENGL_ES3_BIT_KHR,
						   EGL_SURFACE_TYPE,
						   EGL_WINDOW_BIT,
						   EGL_RED_SIZE,
						   8,
						   EGL_GREEN_SIZE,
						   8,
						   EGL_BLUE_SIZE,
						   8,
						   EGL_RECORDABLE_ANDROID,
						   1,
						   EGL_NONE};

	enc->display = eglGetDisplay(EGL_DEFAULT_DISPLAY);
	if (enc->display == EGL_NO_DISPLAY || !eglInitialize(enc->display, NULL, NULL))
		return false;

	EGLint count = 0;
	if (!eglChooseConfig(enc->display, config_attributes, &enc->egl_config, 1, &count) || count < 1)
		return false;

	enc->surface = eglCreateWindowSurface(enc->display, enc->egl_config, (EGLNativeWindowType)enc->window, NULL);
	if (enc->surface == EGL_NO_SURFACE)
		return false;

	enc->present_time = (present_time_fn)eglGetProcAddress("eglPresentationTimeANDROID");
	return enc->present_time != NULL;
}

static bool ensure_gl_context(struct android_encoder *enc)
{
	if (enc->context != EGL_NO_CONTEXT)
		return true;

	static const EGLint context_attributes[] = {EGL_CONTEXT_MAJOR_VERSION, 3, EGL_NONE};

	EGLDisplay previous_display = eglGetCurrentDisplay();
	EGLContext previous_context = eglGetCurrentContext();
	EGLSurface previous_draw = eglGetCurrentSurface(EGL_DRAW);
	EGLSurface previous_read = eglGetCurrentSurface(EGL_READ);

	if (previous_context == EGL_NO_CONTEXT)
		return false;

	enc->context = eglCreateContext(enc->display, enc->egl_config, previous_context, context_attributes);
	if (enc->context == EGL_NO_CONTEXT)
		return false;

	bool ok = eglMakeCurrent(enc->display, enc->surface, enc->surface, enc->context);
	if (ok) {
		eglSwapInterval(enc->display, 0);
		ok = create_gl_objects(enc);
	}

	eglMakeCurrent(previous_display, previous_draw, previous_read, previous_context);

	if (!ok) {
		eglDestroyContext(enc->display, enc->context);
		enc->context = EGL_NO_CONTEXT;
	}

	return ok;
}

static bool sink_active(void *param)
{
	struct android_encoder *enc = param;
	return obs_encoder_active(enc->encoder);
}

static bool sink_draw(void *param, gs_texture_t *texture, uint32_t width, uint32_t height, uint64_t timestamp_ns)
{
	UNUSED_PARAMETER(width);
	UNUSED_PARAMETER(height);

	struct android_encoder *enc = param;

	if (!enc->armed || enc->failed || !texture)
		return false;

	void *object = gs_texture_get_obj(texture);
	if (!object)
		return false;

	if (!ensure_gl_context(enc)) {
		blog(LOG_ERROR, "[android-capture] Could not set up the GPU path for the hardware encoder");
		enc->failed = true;
		return false;
	}

	const uint64_t encode_ns = enc->last_encode_ns;
	const uint64_t timestamp_us = timestamp_ns / 1000;
	const uint64_t reference = enc->last_output_us ? enc->last_output_us : enc->first_us;
	const uint64_t allowed = enc->last_output_us ? enc->frame_us * 12 : 1000000;

	const bool encoder_behind = encode_ns && os_gettime_ns() - encode_ns > 400000000ULL;
	const bool output_behind = reference && timestamp_us > reference + allowed;

	if (encoder_behind || output_behind) {
		if (++enc->guard_skips < 20) {
			enc->stat_skipped++;
			return false;
		}
	}
	enc->guard_skips = 0;

	const GLuint source = *(GLuint *)object;

	EGLDisplay previous_display = eglGetCurrentDisplay();
	EGLContext previous_context = eglGetCurrentContext();
	EGLSurface previous_draw = eglGetCurrentSurface(EGL_DRAW);
	EGLSurface previous_read = eglGetCurrentSurface(EGL_READ);

	GLsync fence = glFenceSync(GL_SYNC_GPU_COMMANDS_COMPLETE, 0);
	glFlush();

	bool ok = eglMakeCurrent(enc->display, enc->surface, enc->surface, enc->context);
	if (ok) {
		if (!enc->swap_nonblocking) {
			eglSwapInterval(enc->display, 0);
			enc->swap_nonblocking = true;
		}

		if (fence) {
			glWaitSync(fence, 0, GL_TIMEOUT_IGNORED);
			glDeleteSync(fence);
		}

		if (!enc->first_us)
			enc->first_us = timestamp_ns / 1000;

		glViewport(0, 0, enc->width, enc->height);
		glDisable(GL_BLEND);
		glDisable(GL_DEPTH_TEST);
		glDisable(GL_SCISSOR_TEST);
		glUseProgram(enc->program);
		glBindVertexArray(enc->vao);
		glActiveTexture(GL_TEXTURE0);
		if (enc->srgb_texture != source) {
			enc->srgb = texture_is_srgb(source);
			enc->srgb_texture = source;
			blog(LOG_INFO, "[android-encoder] compositor texture is %s",
			     enc->srgb ? "sRGB (encoding in shader)" : "plain RGBA");
		}
		glUniform1f(glGetUniformLocation(enc->program, "srgb"), enc->srgb ? 1.0f : 0.0f);
		glBindTexture(GL_TEXTURE_2D, source);
		glBindSampler(0, enc->sampler);
		glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
		glBindTexture(GL_TEXTURE_2D, 0);

		enc->present_time(enc->display, enc->surface, (EGLnsecsANDROID)timestamp_ns);
		const uint64_t swap_start = os_gettime_ns();
		ok = eglSwapBuffers(enc->display, enc->surface);
		const uint64_t swap_end = os_gettime_ns();
		const uint64_t swap_ns = swap_end - swap_start;

		enc->stat_frames++;
		enc->stat_sum_swap_ns += swap_ns;
		if (swap_ns > enc->stat_max_swap_ns)
			enc->stat_max_swap_ns = swap_ns;
		if (!enc->stat_start_ns)
			enc->stat_start_ns = swap_end;
		if (swap_end - enc->stat_start_ns >= 10000000000ULL) {
			blog(LOG_INFO,
			     "[android-encoder] %u frames in 10 s, %u skipped, swap avg %llu us, max %llu us",
			     enc->stat_frames, enc->stat_skipped,
			     (unsigned long long)(enc->stat_frames ? enc->stat_sum_swap_ns / enc->stat_frames / 1000 : 0),
			     (unsigned long long)(enc->stat_max_swap_ns / 1000));
			enc->stat_start_ns = swap_end;
			enc->stat_frames = 0;
			enc->stat_skipped = 0;
			enc->stat_sum_swap_ns = 0;
			enc->stat_max_swap_ns = 0;
		}

		eglMakeCurrent(previous_display, previous_draw, previous_read, previous_context);
	} else if (fence) {
		glDeleteSync(fence);
	}

	return ok;
}

static void *encoder_release_thread(void *data)
{
	struct android_encoder *enc = data;

	if (enc->display != EGL_NO_DISPLAY) {
		if (enc->context != EGL_NO_CONTEXT)
			eglDestroyContext(enc->display, enc->context);
		if (enc->surface != EGL_NO_SURFACE)
			eglDestroySurface(enc->display, enc->surface);
	}

	if (enc->codec) {
		AMediaCodec_stop(enc->codec);
		AMediaCodec_delete(enc->codec);
	}

	if (enc->window)
		ANativeWindow_release(enc->window);

	da_free(enc->header);
	da_free(enc->packet);
	bfree(enc);
	return NULL;
}

static void encoder_destroy(void *data)
{
	struct android_encoder *enc = data;

	if (enc->surface_mode && enc->video)
		obs_remove_texture_sink(enc->video, sink_draw, enc);

	pthread_t thread;
	pthread_attr_t attr;
	pthread_attr_init(&attr);
	pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
	if (pthread_create(&thread, &attr, encoder_release_thread, enc) != 0)
		encoder_release_thread(enc);
	pthread_attr_destroy(&attr);
}

static void *encoder_create(obs_data_t *settings, obs_encoder_t *encoder, const char *mime)
{
	const struct video_output_info *voi = video_output_get_info(obs_encoder_video(encoder));
	const char *rate_control = obs_data_get_string(settings, "rate_control");
	const char *profile = obs_data_get_string(settings, "profile");
	const bool hevc = strcmp(mime, MIME_HEVC) == 0;
	const int keyint = (int)obs_data_get_int(settings, "keyint_sec");

	struct encoder_config config = {
		.mime = mime,
		.width = (int)obs_encoder_get_width(encoder),
		.height = (int)obs_encoder_get_height(encoder),
		.fps_num = voi->fps_num,
		.fps_den = voi->fps_den * obs_encoder_get_frame_rate_divisor(encoder),
		.bitrate = (int)obs_data_get_int(settings, "bitrate") * 1000,
		.bitrate_mode = strcmp(rate_control, "VBR") == 0 ? BITRATE_VBR : BITRATE_CBR,
		.keyint = keyint > 0 ? keyint : 2,
		.color_standard = voi->colorspace == VIDEO_CS_601 ? 4 : 1,
		.color_range = voi->range == VIDEO_RANGE_FULL ? 1 : 2,
	};

	if (hevc)
		config.profile = PROFILE_HEVC_MAIN;
	else if (strcmp(profile, "baseline") == 0)
		config.profile = PROFILE_AVC_BASELINE;
	else if (strcmp(profile, "main") == 0)
		config.profile = PROFILE_AVC_MAIN;
	else
		config.profile = PROFILE_AVC_HIGH;

	struct android_encoder *enc = bzalloc(sizeof(*enc));
	enc->encoder = encoder;
	enc->width = config.width;
	enc->height = config.height;
	enc->display = EGL_NO_DISPLAY;
	enc->context = EGL_NO_CONTEXT;
	enc->surface = EGL_NO_SURFACE;

	const bool surface_capable = obs_encoder_get_frame_rate_divisor(encoder) == 1 &&
				     voi->format == VIDEO_FORMAT_NV12 && voi->colorspace != VIDEO_CS_2100_PQ &&
				     voi->colorspace != VIDEO_CS_2100_HLG;

	if (surface_capable) {
		enc->codec = open_surface_codec(&config);
		if (enc->codec) {
			enc->window = config.window;
			config.window = NULL;
			enc->video = obs_encoder_video(encoder);

			if (open_egl_surface(enc)) {
				enc->surface_mode = true;
			} else {
				blog(LOG_WARNING,
				     "[android-capture] GPU surface input is unavailable, using buffer input");
				if (enc->surface != EGL_NO_SURFACE)
					eglDestroySurface(enc->display, enc->surface);
				enc->surface = EGL_NO_SURFACE;
				ANativeWindow_release(enc->window);
				enc->window = NULL;
				AMediaCodec_stop(enc->codec);
				AMediaCodec_delete(enc->codec);
				enc->codec = NULL;
			}
		}
	}

	if (!enc->codec) {
		config.surface = false;
		enc->codec = open_codec(&config);
	}

	if (!enc->codec) {
		blog(LOG_ERROR, "[android-capture] Failed to start the %s encoder at %dx%d", mime, config.width,
		     config.height);
		obs_encoder_set_last_error(encoder, obs_module_text("Encoder.StartFailed"));
		encoder_destroy(enc);
		return NULL;
	}

	enc->color_format = config.color_format;
	if (!enc->surface_mode)
		read_layout(enc);

	const int64_t frame_us = (int64_t)config.fps_den * 1000000 / (config.fps_num ? config.fps_num : 30);
	enc->frame_us = (uint64_t)frame_us;
	enc->output_timeout_us = frame_us / 2;
	if (enc->output_timeout_us < OUTPUT_TIMEOUT_MIN_US)
		enc->output_timeout_us = OUTPUT_TIMEOUT_MIN_US;
	if (enc->output_timeout_us > OUTPUT_TIMEOUT_MAX_US)
		enc->output_timeout_us = OUTPUT_TIMEOUT_MAX_US;

	blog(LOG_INFO, "[android-capture] %s encoder started: %dx%d, %d kbps, %s, keyframe every %d s, %s input", mime,
	     config.width, config.height, config.bitrate / 1000,
	     config.bitrate_mode == BITRATE_VBR ? "VBR" : "CBR", config.keyint,
	     enc->surface_mode ? "GPU surface" : "buffer");

	char *codec_name = NULL;
	if (AMediaCodec_getName(enc->codec, &codec_name) == AMEDIA_OK && codec_name) {
		blog(LOG_INFO, "[android-capture] using hardware codec %s", codec_name);
		AMediaCodec_releaseName(enc->codec, codec_name);
	}

	if (enc->surface_mode)
		obs_add_texture_sink(enc->video, sink_active, sink_draw, enc);

	return enc;
}

static void *h264_create(obs_data_t *settings, obs_encoder_t *encoder)
{
	return encoder_create(settings, encoder, MIME_AVC);
}

static void *hevc_create(obs_data_t *settings, obs_encoder_t *encoder)
{
	return encoder_create(settings, encoder, MIME_HEVC);
}

static void copy_plane(uint8_t *dst, int dst_stride, const uint8_t *src, uint32_t src_stride, int width, int height)
{
	for (int y = 0; y < height; y++)
		memcpy(dst + (size_t)y * dst_stride, src + (size_t)y * src_stride, width);
}

static bool queue_frame(struct android_encoder *enc, struct encoder_frame *frame, uint64_t time_us)
{
	ssize_t index = AMediaCodec_dequeueInputBuffer(enc->codec, INPUT_TIMEOUT_US);
	if (index < 0)
		return index == AMEDIACODEC_INFO_TRY_AGAIN_LATER;

	size_t capacity = 0;
	uint8_t *buffer = AMediaCodec_getInputBuffer(enc->codec, index, &capacity);
	if (!buffer)
		return false;

	int stride = enc->stride;
	int slice = enc->slice_height;
	size_t needed = (size_t)stride * slice + (size_t)stride * (enc->height / 2);

	if (needed > capacity) {
		stride = enc->width;
		slice = enc->height;
		needed = (size_t)stride * slice + (size_t)stride * (enc->height / 2);
	}

	if (needed > capacity)
		return false;

	uint8_t *chroma = buffer + (size_t)stride * slice;

	copy_plane(buffer, stride, frame->data[0], frame->linesize[0], enc->width, enc->height);

	if (enc->color_format == COLOR_NV12) {
		copy_plane(chroma, stride, frame->data[1], frame->linesize[1], enc->width, enc->height / 2);
	} else {
		copy_plane(chroma, stride / 2, frame->data[1], frame->linesize[1], enc->width / 2, enc->height / 2);
		copy_plane(chroma + (size_t)(stride / 2) * (slice / 2), stride / 2, frame->data[2],
			   frame->linesize[2], enc->width / 2, enc->height / 2);
	}

	return AMediaCodec_queueInputBuffer(enc->codec, index, 0, needed, time_us, 0) == AMEDIA_OK;
}

static void read_header(struct android_encoder *enc)
{
	static const char *const keys[] = {"csd-0", "csd-1"};

	if (enc->header.num)
		return;

	AMediaFormat *format = AMediaCodec_getOutputFormat(enc->codec);
	if (!format)
		return;

	for (size_t i = 0; i < 2; i++) {
		void *data = NULL;
		size_t size = 0;
		if (AMediaFormat_getBuffer(format, keys[i], &data, &size) && data)
			da_push_back_array(enc->header, data, size);
	}

	AMediaFormat_delete(format);
}

static bool read_packet(struct android_encoder *enc, struct encoder_packet *packet, bool *received)
{
	int64_t timeout = enc->output_timeout_us;

	for (;;) {
		AMediaCodecBufferInfo info;
		ssize_t index = AMediaCodec_dequeueOutputBuffer(enc->codec, &info, timeout);

		if (index == AMEDIACODEC_INFO_TRY_AGAIN_LATER)
			return true;
		if (index == INFO_FORMAT_CHANGED) {
			read_header(enc);
			continue;
		}
		if (index == AMEDIACODEC_INFO_OUTPUT_BUFFERS_CHANGED)
			continue;
		if (index < 0)
			return false;

		size_t capacity = 0;
		uint8_t *buffer = AMediaCodec_getOutputBuffer(enc->codec, index, &capacity);

		if (!buffer || info.size <= 0) {
			AMediaCodec_releaseOutputBuffer(enc->codec, index, false);
			continue;
		}

		if (info.flags & FLAG_CODEC_CONFIG) {
			da_resize(enc->header, 0);
			da_push_back_array(enc->header, buffer + info.offset, info.size);
			AMediaCodec_releaseOutputBuffer(enc->codec, index, false);
			continue;
		}

		da_resize(enc->packet, 0);
		da_push_back_array(enc->packet, buffer + info.offset, info.size);
		AMediaCodec_releaseOutputBuffer(enc->codec, index, false);

		const int64_t unit = (int64_t)packet->timebase_num * 1000000;

		packet->data = enc->packet.array;
		packet->size = enc->packet.num;
		packet->type = OBS_ENCODER_VIDEO;
		if (enc->surface_mode) {
			enc->last_output_us = (uint64_t)info.presentationTimeUs;
			int64_t elapsed = info.presentationTimeUs - (int64_t)enc->first_us;
			int64_t pts = elapsed > 0 ? (elapsed * packet->timebase_den + unit / 2) / unit : 0;
			if (pts <= enc->last_pts && enc->last_pts > 0)
				pts = enc->last_pts + 1;
			enc->last_pts = pts;
			packet->pts = pts;
		} else {
			packet->pts = (info.presentationTimeUs * packet->timebase_den + unit / 2) / unit;
		}
		packet->dts = packet->pts;
		packet->keyframe = (info.flags & FLAG_KEY_FRAME) != 0;
		*received = true;
		return true;
	}
}

static bool encoder_encode(void *data, struct encoder_frame *frame, struct encoder_packet *packet, bool *received)
{
	struct android_encoder *enc = data;
	*received = false;

	if (enc->failed)
		return false;

	if (frame && enc->surface_mode) {
		enc->armed = true;
		enc->last_encode_ns = os_gettime_ns();
	} else if (frame) {
		uint64_t time_us =
			util_mul_div64(frame->pts, (uint64_t)packet->timebase_num * 1000000, packet->timebase_den);
		if (!queue_frame(enc, frame, time_us))
			return false;
	}

	return read_packet(enc, packet, received);
}

static bool encoder_update(void *data, obs_data_t *settings)
{
	struct android_encoder *enc = data;
	AMediaFormat *format = AMediaFormat_new();

	AMediaFormat_setInt32(format, "video-bitrate", (int32_t)obs_data_get_int(settings, "bitrate") * 1000);
	media_status_t status = AMediaCodec_setParameters(enc->codec, format);
	AMediaFormat_delete(format);

	return status == AMEDIA_OK;
}

static bool encoder_extra_data(void *data, uint8_t **extra_data, size_t *size)
{
	struct android_encoder *enc = data;

	if (!enc->header.num)
		return false;

	*extra_data = enc->header.array;
	*size = enc->header.num;
	return true;
}

static void encoder_video_info(void *data, struct video_scale_info *info)
{
	struct android_encoder *enc = data;
	info->format = (!enc->surface_mode && enc->color_format == COLOR_I420) ? VIDEO_FORMAT_I420 : VIDEO_FORMAT_NV12;
}

static void encoder_defaults(obs_data_t *settings)
{
	obs_data_set_default_string(settings, "rate_control", "CBR");
	obs_data_set_default_int(settings, "bitrate", 5000);
	obs_data_set_default_int(settings, "keyint_sec", 2);
	obs_data_set_default_string(settings, "profile", "main");
}

static obs_properties_t *encoder_properties(bool hevc)
{
	obs_properties_t *properties = obs_properties_create();

	obs_property_t *list = obs_properties_add_list(properties, "rate_control", obs_module_text("RateControl"),
						       OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
	obs_property_list_add_string(list, "CBR", "CBR");
	obs_property_list_add_string(list, "VBR", "VBR");

	obs_property_t *bitrate =
		obs_properties_add_int(properties, "bitrate", obs_module_text("Bitrate"), 100, 100000, 50);
	obs_property_int_set_suffix(bitrate, " Kbps");

	obs_property_t *keyint = obs_properties_add_int(properties, "keyint_sec",
							obs_module_text("KeyframeInterval"), 0, 20, 1);
	obs_property_int_set_suffix(keyint, " s");

	if (!hevc) {
		list = obs_properties_add_list(properties, "profile", obs_module_text("Profile"), OBS_COMBO_TYPE_LIST,
					       OBS_COMBO_FORMAT_STRING);
		obs_property_list_add_string(list, "high", "high");
		obs_property_list_add_string(list, "main", "main");
		obs_property_list_add_string(list, "baseline", "baseline");
	}

	return properties;
}

static obs_properties_t *h264_properties(void *data)
{
	UNUSED_PARAMETER(data);
	return encoder_properties(false);
}

static obs_properties_t *hevc_properties(void *data)
{
	UNUSED_PARAMETER(data);
	return encoder_properties(true);
}

static struct obs_encoder_info h264_info = {
	.id = "android_mediacodec_h264",
	.type = OBS_ENCODER_VIDEO,
	.codec = "h264",
	.get_name = h264_name,
	.create = h264_create,
	.destroy = encoder_destroy,
	.encode = encoder_encode,
	.update = encoder_update,
	.get_defaults = encoder_defaults,
	.get_properties = h264_properties,
	.get_extra_data = encoder_extra_data,
	.get_video_info = encoder_video_info,
	.caps = OBS_ENCODER_CAP_DYN_BITRATE,
};

static struct obs_encoder_info hevc_info = {
	.id = "android_mediacodec_hevc",
	.type = OBS_ENCODER_VIDEO,
	.codec = "hevc",
	.get_name = hevc_name,
	.create = hevc_create,
	.destroy = encoder_destroy,
	.encode = encoder_encode,
	.update = encoder_update,
	.get_defaults = encoder_defaults,
	.get_properties = hevc_properties,
	.get_extra_data = encoder_extra_data,
	.get_video_info = encoder_video_info,
	.caps = OBS_ENCODER_CAP_DYN_BITRATE,
};

void android_encoders_register(void)
{
	if (probe(MIME_HEVC, PROFILE_HEVC_MAIN))
		obs_register_encoder(&hevc_info);
	else
		blog(LOG_INFO, "[android-capture] No hardware HEVC encoder, H.265 is unavailable");

	if (probe(MIME_AVC, PROFILE_AVC_HIGH))
		obs_register_encoder(&h264_info);
	else
		blog(LOG_INFO, "[android-capture] No hardware H.264 encoder, using x264");
}
