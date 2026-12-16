#pragma once

#include <dlfcn.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define OBS_SURFACE_LOCK_READ_ONLY 1u

struct obs_surface_api {
	uint32_t (*get_id)(void *surface);
	void *(*lookup)(uint32_t id);
	int (*lock)(void *surface, uint32_t options, uint32_t *seed);
	int (*unlock)(void *surface, uint32_t options, uint32_t *seed);
	void *(*base_address)(void *surface);
	void *(*plane_base_address)(void *surface, size_t plane);
	size_t (*bytes_per_row)(void *surface);
	size_t (*plane_bytes_per_row)(void *surface, size_t plane);
	size_t (*width)(void *surface);
	size_t (*height)(void *surface);
	void *(*from_pixel_buffer)(void *pixel_buffer);
};

static inline const struct obs_surface_api *obs_surface_get_api(void)
{
	static struct obs_surface_api api;
	static bool loaded;
	static bool available;

	if (loaded)
		return available ? &api : NULL;

	loaded = true;

	void *handle = dlopen("/System/Library/PrivateFrameworks/IOSurface.framework/IOSurface", RTLD_LAZY);
	if (!handle)
		handle = dlopen("/System/Library/Frameworks/IOSurface.framework/IOSurface", RTLD_LAZY);
	if (!handle)
		handle = RTLD_DEFAULT;

	api.get_id = (uint32_t(*)(void *))dlsym(handle, "IOSurfaceGetID");
	api.lookup = (void *(*)(uint32_t))dlsym(handle, "IOSurfaceLookup");
	api.lock = (int (*)(void *, uint32_t, uint32_t *))dlsym(handle, "IOSurfaceLock");
	api.unlock = (int (*)(void *, uint32_t, uint32_t *))dlsym(handle, "IOSurfaceUnlock");
	api.base_address = (void *(*)(void *))dlsym(handle, "IOSurfaceGetBaseAddress");
	api.plane_base_address = (void *(*)(void *, size_t))dlsym(handle, "IOSurfaceGetBaseAddressOfPlane");
	api.bytes_per_row = (size_t(*)(void *))dlsym(handle, "IOSurfaceGetBytesPerRow");
	api.plane_bytes_per_row = (size_t(*)(void *, size_t))dlsym(handle, "IOSurfaceGetBytesPerRowOfPlane");
	api.width = (size_t(*)(void *))dlsym(handle, "IOSurfaceGetWidth");
	api.height = (size_t(*)(void *))dlsym(handle, "IOSurfaceGetHeight");

	api.from_pixel_buffer = (void *(*)(void *))dlsym(RTLD_DEFAULT, "CVPixelBufferGetIOSurface");

	available = api.from_pixel_buffer && api.get_id && api.lookup && api.lock && api.unlock && api.base_address &&
		    api.plane_base_address && api.bytes_per_row && api.plane_bytes_per_row && api.width && api.height;

	return available ? &api : NULL;
}
