#pragma once

#include <EGL/egl.h>
#include <GLES3/gl32.h>
#include <GLES2/gl2ext.h>

#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

static inline bool gl_android_has_extension(const char *name)
{
	const char *extensions = (const char *)glGetString(GL_EXTENSIONS);
	size_t length = strlen(name);

	while (extensions && (extensions = strstr(extensions, name)) != NULL) {
		if (extensions[length] == ' ' || extensions[length] == '\0')
			return true;
		extensions += length;
	}

	return false;
}

#define GLAD_GL_VERSION_3_3 1
#define GLAD_GL_VERSION_4_3 0
#define GLAD_GL_NV_copy_image 0
#define GLAD_GL_ARB_copy_image 1
#define GLAD_GL_NVX_gpu_memory_info 0
#define GLAD_GL_EXT_texture_sRGB_decode gl_android_has_extension("GL_EXT_texture_sRGB_decode")
#define GLAD_GL_EXT_texture_filter_anisotropic gl_android_has_extension("GL_EXT_texture_filter_anisotropic")
#define GLAD_GL_ARB_texture_filter_anisotropic 0

#define GL_BGRA GL_RGBA
#define GL_FRAMEBUFFER_SRGB GL_FRAMEBUFFER_SRGB_EXT
#define GL_R16 GL_R16_EXT
#define GL_RG16 GL_RG16_EXT
#define GL_RGBA16 GL_RGBA16_EXT
#define GL_TEXTURE_RECTANGLE 0x84F5
#define GL_MIRROR_CLAMP_EXT GL_MIRRORED_REPEAT
#define GL_READ_ONLY 0x88B8
#define GL_WRITE_ONLY 0x88B9
#define GL_TIMESTAMP 0x8E28
#define GL_TIME_ELAPSED 0x88BF

static inline void *gl_android_map_buffer(GLenum target, GLenum access)
{
	GLint size = 0;

	glGetBufferParameteriv(target, GL_BUFFER_SIZE, &size);

	return glMapBufferRange(target, 0, size,
				access == GL_READ_ONLY ? GL_MAP_READ_BIT
						       : GL_MAP_WRITE_BIT | GL_MAP_INVALIDATE_BUFFER_BIT);
}

static inline void gl_android_query_counter(GLuint id, GLenum target)
{
	(void)id;
	(void)target;
}

static inline void gl_android_get_query_object_ui64(GLuint id, GLenum name, uint64_t *value)
{
	GLuint result = 0;

	if (name == GL_QUERY_RESULT_AVAILABLE)
		result = GL_TRUE;

	(void)id;
	*value = result;
}

static inline void gl_android_get_query_object_iv(GLuint id, GLenum name, GLint *value)
{
	(void)id;
	*value = name == GL_QUERY_RESULT_AVAILABLE ? GL_TRUE : 0;
}

#define glPushDebugGroupKHR glPushDebugGroup
#define glPopDebugGroupKHR glPopDebugGroup
#define glMapBuffer gl_android_map_buffer
#define glClearDepth glClearDepthf
#define glQueryCounter gl_android_query_counter
#define glGetQueryObjectiv gl_android_get_query_object_iv
#define glGetQueryObjectui64v gl_android_get_query_object_ui64
#define glCopyImageSubDataNV glCopyImageSubData

static inline void gl_android_swap_red_blue(uint8_t *dst, const uint8_t *src, size_t bytes)
{
	for (size_t i = 0; i + 3 < bytes; i += 4) {
		uint8_t red = src[i + 2];
		uint8_t blue = src[i];

		dst[i] = red;
		dst[i + 1] = src[i + 1];
		dst[i + 2] = blue;
		dst[i + 3] = src[i + 3];
	}
}
