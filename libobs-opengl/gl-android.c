#include "gl-subsystem.h"

#include <EGL/eglext.h>
#include <util/platform.h>

#ifdef __ANDROID__
#include <android/native_window.h>
#include <obs-android.h>
#endif

struct gl_windowinfo {
	EGLSurface surface;
	void *window;
};

struct gl_platform {
	EGLDisplay display;
	EGLConfig config;
	EGLContext context;
	EGLSurface pbuffer;
};

static const EGLint config_attributes[] = {EGL_RENDERABLE_TYPE,
					   EGL_OPENGL_ES3_BIT_KHR,
					   EGL_SURFACE_TYPE,
#ifdef __ANDROID__
					   EGL_WINDOW_BIT | EGL_PBUFFER_BIT,
#else
					   EGL_PBUFFER_BIT,
#endif
					   EGL_RED_SIZE,
					   8,
					   EGL_GREEN_SIZE,
					   8,
					   EGL_BLUE_SIZE,
					   8,
					   EGL_ALPHA_SIZE,
					   8,
					   EGL_NONE};

static const EGLint context_attributes[] = {EGL_CONTEXT_MAJOR_VERSION, 3, EGL_CONTEXT_MINOR_VERSION, 2, EGL_NONE};

static const EGLint pbuffer_attributes[] = {EGL_WIDTH, 2, EGL_HEIGHT, 2, EGL_NONE};

static bool choose_config(EGLDisplay display, EGLConfig *config)
{
	static const EGLint channels[] = {EGL_RED_SIZE, EGL_GREEN_SIZE, EGL_BLUE_SIZE, EGL_ALPHA_SIZE};
	EGLConfig configs[256];
	EGLint count = 0;

	if (!eglChooseConfig(display, config_attributes, configs, 256, &count))
		return false;

	for (EGLint i = 0; i < count; i++) {
		bool exact = true;

		for (size_t c = 0; c < 4; c++) {
			EGLint size = 0;
			eglGetConfigAttrib(display, configs[i], channels[c], &size);
			exact = exact && size == 8;
		}

		if (exact) {
			*config = configs[i];
			return true;
		}
	}

	return false;
}

extern struct gl_windowinfo *gl_windowinfo_create(const struct gs_init_data *info)
{
	if (!info->window.display)
		return NULL;

	struct gl_windowinfo *wi = bzalloc(sizeof(struct gl_windowinfo));
	wi->surface = EGL_NO_SURFACE;
	wi->window = info->window.display;

#ifdef __ANDROID__
	ANativeWindow_acquire(wi->window);
#endif

	return wi;
}

extern void gl_windowinfo_destroy(struct gl_windowinfo *wi)
{
	if (!wi)
		return;

#ifdef __ANDROID__
	ANativeWindow_release(wi->window);
#endif

	bfree(wi);
}

extern struct gl_platform *gl_platform_create(gs_device_t *device, uint32_t adapter)
{
	UNUSED_PARAMETER(adapter);

	struct gl_platform *plat = bzalloc(sizeof(struct gl_platform));

	device->plat = plat;
	plat->display = eglGetDisplay(EGL_DEFAULT_DISPLAY);

	if (plat->display == EGL_NO_DISPLAY || !eglInitialize(plat->display, NULL, NULL)) {
		blog(LOG_ERROR, "Failed to initialize EGL: 0x%X", eglGetError());
		goto fail;
	}

	eglBindAPI(EGL_OPENGL_ES_API);

	if (!choose_config(plat->display, &plat->config)) {
		blog(LOG_ERROR, "Unable to find a suitable EGL config: 0x%X", eglGetError());
		goto fail;
	}

	plat->context = eglCreateContext(plat->display, plat->config, EGL_NO_CONTEXT, context_attributes);
	if (plat->context == EGL_NO_CONTEXT) {
		blog(LOG_ERROR, "OpenGL ES 3.2 is required: 0x%X", eglGetError());
		goto fail;
	}

	plat->pbuffer = eglCreatePbufferSurface(plat->display, plat->config, pbuffer_attributes);
	if (plat->pbuffer == EGL_NO_SURFACE) {
		blog(LOG_ERROR, "Failed to create EGL pbuffer: 0x%X", eglGetError());
		goto fail;
	}

	if (!eglMakeCurrent(plat->display, plat->pbuffer, plat->pbuffer, plat->context)) {
		blog(LOG_ERROR, "Failed to make context current: 0x%X", eglGetError());
		goto fail;
	}

	return plat;

fail:
	if (plat->pbuffer != EGL_NO_SURFACE)
		eglDestroySurface(plat->display, plat->pbuffer);
	if (plat->context != EGL_NO_CONTEXT)
		eglDestroyContext(plat->display, plat->context);
	bfree(plat);
	device->plat = NULL;
	return NULL;
}

extern void gl_platform_destroy(struct gl_platform *plat)
{
	if (!plat)
		return;

	eglMakeCurrent(plat->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
	eglDestroySurface(plat->display, plat->pbuffer);
	eglDestroyContext(plat->display, plat->context);
	bfree(plat);
}

extern bool gl_platform_init_swapchain(struct gs_swap_chain *swap)
{
	const struct gl_platform *plat = swap->device->plat;

	swap->wi->surface =
		eglCreateWindowSurface(plat->display, plat->config, (EGLNativeWindowType)swap->wi->window, NULL);

	if (swap->wi->surface == EGL_NO_SURFACE) {
		blog(LOG_ERROR, "Cannot create window EGL surface: 0x%X", eglGetError());
		return false;
	}

	return true;
}

extern void gl_platform_cleanup_swapchain(struct gs_swap_chain *swap)
{
	if (swap->wi && swap->wi->surface != EGL_NO_SURFACE) {
		eglDestroySurface(swap->device->plat->display, swap->wi->surface);
		swap->wi->surface = EGL_NO_SURFACE;
	}
}

extern void device_enter_context(gs_device_t *device)
{
	const struct gl_platform *plat = device->plat;
	EGLSurface surface = device->cur_swap ? device->cur_swap->wi->surface : plat->pbuffer;

	if (!eglMakeCurrent(plat->display, surface, surface, plat->context)) {
		static uint64_t last_report;
		const uint64_t now = os_gettime_ns();

		if (!last_report || now - last_report > 5000000000ULL) {
			last_report = now;
			blog(LOG_ERROR, "Failed to make context current: 0x%X", eglGetError());
		}

		if (surface != plat->pbuffer)
			eglMakeCurrent(plat->display, plat->pbuffer, plat->pbuffer, plat->context);
	}
}

extern void device_leave_context(gs_device_t *device)
{
	device->cur_render_target = NULL;
	device->cur_zstencil_buffer = NULL;
	device->cur_vertex_buffer = NULL;
	device->cur_index_buffer = NULL;
	device->cur_swap = NULL;
	device->cur_fbo = NULL;

	if (!eglMakeCurrent(device->plat->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT))
		blog(LOG_ERROR, "Failed to reset current context: 0x%X", eglGetError());
}

extern bool device_enum_adapters(gs_device_t *device, bool (*callback)(void *param, const char *name, uint32_t id),
				 void *param)
{
	UNUSED_PARAMETER(device);
	callback(param, "Android GPU", 0);
	return true;
}

extern void *device_get_device_obj(gs_device_t *device)
{
	return device->plat->context;
}

extern void gl_getclientsize(const struct gs_swap_chain *swap, uint32_t *width, uint32_t *height)
{
	EGLint value = 0;

	if (eglQuerySurface(swap->device->plat->display, swap->wi->surface, EGL_WIDTH, &value))
		*width = (uint32_t)value;
	if (eglQuerySurface(swap->device->plat->display, swap->wi->surface, EGL_HEIGHT, &value))
		*height = (uint32_t)value;
}

extern void gl_clear_context(gs_device_t *device)
{
	eglMakeCurrent(device->plat->display, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
}

extern void gl_update(gs_device_t *device)
{
	UNUSED_PARAMETER(device);
}

extern void device_load_swapchain(gs_device_t *device, gs_swapchain_t *swap)
{
	if (device->cur_swap == swap)
		return;

	device->cur_swap = swap;
	device_enter_context(device);
}

extern bool device_is_present_ready(gs_device_t *device)
{
	UNUSED_PARAMETER(device);
	return true;
}

extern void device_present(gs_device_t *device)
{
	if (!device->cur_swap)
		return;

#ifdef __ANDROID__
	if (obs_android_surfaces_paused())
		return;
#endif

	eglSwapInterval(device->plat->display, 0);

	if (!eglSwapBuffers(device->plat->display, device->cur_swap->wi->surface))
		blog(LOG_DEBUG, "eglSwapBuffers failed: 0x%X", eglGetError());
}

extern bool device_is_monitor_hdr(gs_device_t *device, void *monitor)
{
	UNUSED_PARAMETER(device);
	UNUSED_PARAMETER(monitor);
	return false;
}

extern struct gs_texture *device_texture_create_from_dmabuf(gs_device_t *device, unsigned int width,
							    unsigned int height, uint32_t drm_format,
							    enum gs_color_format color_format, uint32_t n_planes,
							    const int *fds, const uint32_t *strides,
							    const uint32_t *offsets, const uint64_t *modifiers)
{
	UNUSED_PARAMETER(device);
	UNUSED_PARAMETER(width);
	UNUSED_PARAMETER(height);
	UNUSED_PARAMETER(drm_format);
	UNUSED_PARAMETER(color_format);
	UNUSED_PARAMETER(n_planes);
	UNUSED_PARAMETER(fds);
	UNUSED_PARAMETER(strides);
	UNUSED_PARAMETER(offsets);
	UNUSED_PARAMETER(modifiers);
	return NULL;
}

extern bool device_query_dmabuf_capabilities(gs_device_t *device, enum gs_dmabuf_flags *dmabuf_flags,
					     uint32_t **drm_formats, size_t *n_formats)
{
	UNUSED_PARAMETER(device);
	*dmabuf_flags = GS_DMABUF_FLAG_NONE;
	*drm_formats = NULL;
	*n_formats = 0;
	return false;
}

extern bool device_query_dmabuf_modifiers_for_format(gs_device_t *device, uint32_t drm_format, uint64_t **modifiers,
						     size_t *n_modifiers)
{
	UNUSED_PARAMETER(device);
	UNUSED_PARAMETER(drm_format);
	*modifiers = NULL;
	*n_modifiers = 0;
	return false;
}

struct gs_texture *device_texture_create_from_pixmap(gs_device_t *device, uint32_t width, uint32_t height,
						     enum gs_color_format color_format, uint32_t target, void *pixmap)
{
	UNUSED_PARAMETER(device);
	UNUSED_PARAMETER(width);
	UNUSED_PARAMETER(height);
	UNUSED_PARAMETER(color_format);
	UNUSED_PARAMETER(target);
	UNUSED_PARAMETER(pixmap);
	return NULL;
}

bool device_query_sync_capabilities(gs_device_t *device)
{
	UNUSED_PARAMETER(device);
	return false;
}

gs_sync_t *device_sync_create(gs_device_t *device)
{
	UNUSED_PARAMETER(device);
	return NULL;
}

gs_sync_t *device_sync_create_from_syncobj_timeline_point(gs_device_t *device, int syncobj_fd, uint64_t timeline_point)
{
	UNUSED_PARAMETER(device);
	UNUSED_PARAMETER(syncobj_fd);
	UNUSED_PARAMETER(timeline_point);
	return NULL;
}

void device_sync_destroy(gs_device_t *device, gs_sync_t *sync)
{
	UNUSED_PARAMETER(device);
	UNUSED_PARAMETER(sync);
}

bool device_sync_export_syncobj_timeline_point(gs_device_t *device, gs_sync_t *sync, int syncobj_fd,
					       uint64_t timeline_point)
{
	UNUSED_PARAMETER(device);
	UNUSED_PARAMETER(sync);
	UNUSED_PARAMETER(syncobj_fd);
	UNUSED_PARAMETER(timeline_point);
	return false;
}

bool device_sync_signal_syncobj_timeline_point(gs_device_t *device, int syncobj_fd, uint64_t timeline_point)
{
	UNUSED_PARAMETER(device);
	UNUSED_PARAMETER(syncobj_fd);
	UNUSED_PARAMETER(timeline_point);
	return false;
}

bool device_sync_wait(gs_device_t *device, gs_sync_t *sync)
{
	UNUSED_PARAMETER(device);
	UNUSED_PARAMETER(sync);
	return false;
}
