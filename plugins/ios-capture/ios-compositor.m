#import <Accelerate/Accelerate.h>
#import <Foundation/Foundation.h>

#include <math.h>
#include <pthread.h>
#include <pthread/qos.h>

#include <graphics/graphics.h>
#include <graphics/matrix4.h>
#include <util/bmem.h>
#include <util/platform.h>
#include <util/threading.h>
#include <util/darray.h>

#include "ios-capture.h"

#define MAX_HELD_FRAMES 64

#define MAX_SNAPSHOTS 32
#define SNAPSHOT_INTERVAL_NS 250000000ULL
#define SNAPSHOT_MAX_DIMENSION 4096

struct snapshot {
	long refs;
	uint32_t width;
	uint32_t height;
	enum video_format format;
	bool full_range;
	bool premultiplied;
	uint8_t *data;
	uint8_t *data_chroma;
	uint32_t linesize;
	uint32_t linesize_chroma;
};

struct snapshot_entry {
	obs_source_t *source;
	struct snapshot *snapshot;
	gs_texrender_t *render;
	gs_stagesurf_t *stage;
	uint32_t stage_width;
	uint32_t stage_height;
	bool seen;
};

struct held_frame {
	obs_source_t *source;
	struct snapshot *snapshot;
	struct obs_source_frame *frame;
	struct obs_sceneitem_crop crop;
	struct matrix4 box;
};

struct compose_context {
	struct held_frame held[MAX_HELD_FRAMES];
	size_t held_count;
	size_t wanted_count;
	size_t visible_count;
	size_t fresh_count;
	uint32_t base_width;
	uint32_t base_height;
	uint32_t out_width;
	uint32_t out_height;
};

struct work_buffer {
	uint8_t *data;
	size_t capacity;
};

static pthread_t compositor_thread;
static volatile bool compositor_running;
static bool compositor_started;
static bool have_frame;

static uint32_t canvas_width;
static uint32_t canvas_height;
static uint8_t *luma_buffer;
static uint8_t *chroma_buffer;
static size_t luma_capacity;
static size_t chroma_capacity;

static struct work_buffer canvas_rgba;
static struct work_buffer scaled_luma;
static struct work_buffer scaled_chroma;
static struct work_buffer scaled_rgba;
static struct work_buffer mirrored_rgba;

static uint8_t *work_reserve(struct work_buffer *buffer, size_t size)
{
	if (size > buffer->capacity) {
		buffer->data = brealloc(buffer->data, size);
		buffer->capacity = size;
	}
	return buffer->data;
}

static pthread_mutex_t snapshot_mutex = PTHREAD_MUTEX_INITIALIZER;
static struct snapshot_entry snapshot_entries[MAX_SNAPSHOTS];
static size_t snapshot_count;
static uint64_t last_snapshot_ns;
static bool snapshot_callback_added;

static void snapshot_release(struct snapshot *snapshot)
{
	if (!snapshot)
		return;

	pthread_mutex_lock(&snapshot_mutex);
	bool last = --snapshot->refs == 0;
	pthread_mutex_unlock(&snapshot_mutex);

	if (last) {
		bfree(snapshot->data);
		bfree(snapshot->data_chroma);
		bfree(snapshot);
	}
}

static struct snapshot *snapshot_acquire(obs_source_t *source)
{
	struct snapshot *found = NULL;

	pthread_mutex_lock(&snapshot_mutex);
	for (size_t i = 0; i < snapshot_count; i++) {
		if (snapshot_entries[i].source == source && snapshot_entries[i].snapshot) {
			found = snapshot_entries[i].snapshot;
			found->refs++;
			break;
		}
	}
	pthread_mutex_unlock(&snapshot_mutex);

	return found;
}

static void snapshot_entry_destroy(struct snapshot_entry *entry)
{
	if (entry->render)
		gs_texrender_destroy(entry->render);
	if (entry->stage)
		gs_stagesurface_destroy(entry->stage);
	entry->render = NULL;
	entry->stage = NULL;
	snapshot_release(entry->snapshot);
	entry->snapshot = NULL;
}

static struct snapshot_entry *snapshot_entry_for(obs_source_t *source)
{
	for (size_t i = 0; i < snapshot_count; i++) {
		if (snapshot_entries[i].source == source)
			return &snapshot_entries[i];
	}

	if (snapshot_count >= MAX_SNAPSHOTS)
		return NULL;

	pthread_mutex_lock(&snapshot_mutex);
	struct snapshot_entry *entry = &snapshot_entries[snapshot_count];
	memset(entry, 0, sizeof(*entry));
	entry->source = source;
	snapshot_count++;
	pthread_mutex_unlock(&snapshot_mutex);
	return entry;
}

static void snapshot_capture(struct snapshot_entry *entry, obs_source_t *source, uint32_t width, uint32_t height)
{
	if (!entry->render)
		entry->render = gs_texrender_create(GS_BGRA, GS_ZS_NONE);
	if (!entry->render)
		return;

	gs_texrender_reset(entry->render);
	if (!gs_texrender_begin(entry->render, width, height))
		return;

	struct vec4 clear;
	vec4_zero(&clear);
	gs_clear(GS_CLEAR_COLOR, &clear, 0.0f, 0);
	gs_ortho(0.0f, (float)width, 0.0f, (float)height, -100.0f, 100.0f);

	gs_blend_state_push();
	gs_blend_function_separate(GS_BLEND_SRCALPHA, GS_BLEND_INVSRCALPHA, GS_BLEND_ONE, GS_BLEND_INVSRCALPHA);
	obs_source_video_render(source);
	gs_blend_state_pop();

	gs_texrender_end(entry->render);

	if (entry->stage && (entry->stage_width != width || entry->stage_height != height)) {
		gs_stagesurface_destroy(entry->stage);
		entry->stage = NULL;
	}
	if (!entry->stage) {
		entry->stage = gs_stagesurface_create(width, height, GS_BGRA);
		entry->stage_width = width;
		entry->stage_height = height;
	}
	if (!entry->stage)
		return;

	gs_stage_texture(entry->stage, gs_texrender_get_texture(entry->render));

	uint8_t *mapped;
	uint32_t linesize;
	if (!gs_stagesurface_map(entry->stage, &mapped, &linesize))
		return;

	struct snapshot *snapshot = bzalloc(sizeof(*snapshot));
	snapshot->refs = 1;
	snapshot->width = width;
	snapshot->height = height;
	snapshot->format = VIDEO_FORMAT_BGRA;
	snapshot->full_range = true;
	snapshot->premultiplied = true;
	snapshot->linesize = width * 4;
	snapshot->data = bmalloc((size_t)width * height * 4);
	for (uint32_t y = 0; y < height; y++)
		memcpy(snapshot->data + (size_t)y * width * 4, mapped + (size_t)y * linesize, (size_t)width * 4);

	gs_stagesurface_unmap(entry->stage);

	pthread_mutex_lock(&snapshot_mutex);
	struct snapshot *old = entry->snapshot;
	entry->snapshot = snapshot;
	pthread_mutex_unlock(&snapshot_mutex);

	snapshot_release(old);
}

static struct snapshot *snapshot_from_frame(const struct obs_source_frame *frame)
{
	bool nv12 = frame->format == VIDEO_FORMAT_NV12;
	bool packed = frame->format == VIDEO_FORMAT_BGRA || frame->format == VIDEO_FORMAT_BGRX ||
		      frame->format == VIDEO_FORMAT_RGBA;
	if ((!nv12 && !packed) || !frame->width || !frame->height || !frame->data[0])
		return NULL;
	if (nv12 && !frame->data[1])
		return NULL;

	struct snapshot *snapshot = bzalloc(sizeof(*snapshot));
	snapshot->refs = 1;
	snapshot->width = frame->width;
	snapshot->height = frame->height;
	snapshot->format = frame->format;
	snapshot->full_range = frame->full_range;
	snapshot->premultiplied = false;
	snapshot->linesize = frame->linesize[0];
	snapshot->data = bmemdup(frame->data[0], (size_t)frame->linesize[0] * frame->height);
	if (nv12) {
		snapshot->linesize_chroma = frame->linesize[1];
		snapshot->data_chroma = bmemdup(frame->data[1], (size_t)frame->linesize[1] * (frame->height / 2));
	}
	return snapshot;
}

static void snapshot_store(obs_source_t *source, struct snapshot *snapshot)
{
	if (!snapshot)
		return;

	struct snapshot *old = NULL;
	bool stored = false;

	pthread_mutex_lock(&snapshot_mutex);
	struct snapshot_entry *entry = NULL;
	for (size_t i = 0; i < snapshot_count; i++) {
		if (snapshot_entries[i].source == source) {
			entry = &snapshot_entries[i];
			break;
		}
	}
	if (!entry && snapshot_count < MAX_SNAPSHOTS) {
		entry = &snapshot_entries[snapshot_count++];
		memset(entry, 0, sizeof(*entry));
		entry->source = source;
		entry->seen = true;
	}
	if (entry) {
		old = entry->snapshot;
		entry->snapshot = snapshot;
		stored = true;
	}
	pthread_mutex_unlock(&snapshot_mutex);

	if (!stored) {
		snapshot_release(snapshot);
		return;
	}
	snapshot_release(old);
}

static bool snapshot_item(obs_scene_t *scene, obs_sceneitem_t *item, void *param)
{
	UNUSED_PARAMETER(scene);
	UNUSED_PARAMETER(param);

	if (!obs_sceneitem_visible(item) || obs_sceneitem_is_group(item))
		return true;

	obs_source_t *source = obs_sceneitem_get_source(item);
	if (!source)
		return true;

	uint32_t width = obs_source_get_width(source);
	uint32_t height = obs_source_get_height(source);
	if (!width || !height || width > SNAPSHOT_MAX_DIMENSION || height > SNAPSHOT_MAX_DIMENSION)
		return true;

	struct snapshot_entry *entry = snapshot_entry_for(source);
	if (!entry)
		return true;

	entry->seen = true;
	snapshot_capture(entry, source, width, height);
	return true;
}

static void snapshot_pass(void *param)
{
	UNUSED_PARAMETER(param);

	if (obs_get_external_video_mode())
		return;

	uint64_t now = os_gettime_ns();
	if (now - last_snapshot_ns < SNAPSHOT_INTERVAL_NS)
		return;
	last_snapshot_ns = now;

	for (size_t i = 0; i < snapshot_count; i++)
		snapshot_entries[i].seen = false;

	obs_source_t *program = obs_get_output_source(0);
	if (program) {
		obs_source_t *scene_source = program;
		obs_source_t *active = NULL;
		if (obs_source_get_type(program) == OBS_SOURCE_TYPE_TRANSITION) {
			active = obs_transition_get_active_source(program);
			if (active)
				scene_source = active;
		}

		obs_scene_t *scene = obs_scene_from_source(scene_source);
		if (scene)
			obs_scene_enum_items(scene, snapshot_item, NULL);

		if (active)
			obs_source_release(active);
		obs_source_release(program);
	}

	for (size_t i = 0; i < snapshot_count;) {
		if (snapshot_entries[i].seen) {
			i++;
			continue;
		}

		pthread_mutex_lock(&snapshot_mutex);
		struct snapshot_entry removed = snapshot_entries[i];
		snapshot_entries[i] = snapshot_entries[--snapshot_count];
		pthread_mutex_unlock(&snapshot_mutex);

		snapshot_entry_destroy(&removed);
	}
}

static uint64_t last_signature;

static uint64_t hash_bytes(uint64_t hash, const void *data, size_t size)
{
	const uint8_t *bytes = data;
	for (size_t i = 0; i < size; i++) {
		hash ^= bytes[i];
		hash *= 1099511628211ULL;
	}
	return hash;
}

static bool compose_item(obs_scene_t *scene, obs_sceneitem_t *item, void *param)
{
	UNUSED_PARAMETER(scene);
	struct compose_context *context = param;

	if (!obs_sceneitem_visible(item) || obs_sceneitem_is_group(item))
		return true;

	context->visible_count++;

	obs_source_t *source = obs_sceneitem_get_source(item);
	if (!source)
		return true;

	if (!(obs_source_get_output_flags(source) & OBS_SOURCE_ASYNC_VIDEO)) {
		if (context->held_count >= MAX_HELD_FRAMES)
			return true;

		struct snapshot *snapshot = snapshot_acquire(source);
		if (!snapshot)
			return true;

		struct held_frame *held = &context->held[context->held_count++];
		memset(held, 0, sizeof(*held));
		held->snapshot = snapshot;
		obs_sceneitem_get_crop(item, &held->crop);
		obs_sceneitem_get_box_transform(item, &held->box);
		return true;
	}

	context->wanted_count++;

	if (context->held_count >= MAX_HELD_FRAMES)
		return true;

	struct obs_source_frame *frame = obs_source_get_frame(source);
	if (!frame) {
		struct snapshot *cached = snapshot_acquire(source);
		if (!cached)
			return true;

		struct held_frame *held = &context->held[context->held_count++];
		memset(held, 0, sizeof(*held));
		held->snapshot = cached;
		obs_sceneitem_get_crop(item, &held->crop);
		obs_sceneitem_get_box_transform(item, &held->box);
		return true;
	}

	obs_source_t *held_source = obs_source_get_ref(source);
	if (!held_source) {
		obs_source_release_frame(source, frame);
		return true;
	}

	snapshot_store(source, snapshot_from_frame(frame));
	context->fresh_count++;

	struct held_frame *held = &context->held[context->held_count++];
	memset(held, 0, sizeof(*held));
	held->source = held_source;
	held->frame = frame;
	obs_sceneitem_get_crop(item, &held->crop);
	obs_sceneitem_get_box_transform(item, &held->box);
	return true;
}

static bool prepare_buffers(uint32_t width, uint32_t height)
{
	if (canvas_width == width && canvas_height == height && luma_buffer && chroma_buffer)
		return true;

	size_t luma = (size_t)width * height;
	size_t chroma = (size_t)width * (height / 2);
	if (luma > luma_capacity) {
		luma_buffer = brealloc(luma_buffer, luma);
		luma_capacity = luma;
	}
	if (chroma > chroma_capacity) {
		chroma_buffer = brealloc(chroma_buffer, chroma);
		chroma_capacity = chroma;
	}

	canvas_width = width;
	canvas_height = height;
	have_frame = false;
	return true;
}

static bool conversion_info(bool full, vImage_ARGBToYpCbCr *info)
{
	vImage_YpCbCrPixelRange range = full ? (vImage_YpCbCrPixelRange){0, 128, 255, 255, 255, 1, 255, 0}
					     : (vImage_YpCbCrPixelRange){16, 128, 235, 240, 235, 16, 240, 16};
	return vImageConvert_ARGBToYpCbCr_GenerateConversion(kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2, &range, info,
							      kvImageARGB8888, kvImage420Yp8_CbCr8,
							      kvImageNoFlags) == kvImageNoError;
}

static bool reverse_info(bool full, vImage_YpCbCrToARGB *info)
{
	vImage_YpCbCrPixelRange range = full ? (vImage_YpCbCrPixelRange){0, 128, 255, 255, 255, 1, 255, 0}
					     : (vImage_YpCbCrPixelRange){16, 128, 235, 240, 235, 16, 240, 16};
	return vImageConvert_YpCbCrToARGB_GenerateConversion(kvImage_YpCbCrToARGBMatrix_ITU_R_709_2, &range, info,
							      kvImage420Yp8_CbCr8, kvImageARGB8888,
							      kvImageNoFlags) == kvImageNoError;
}

static bool compose_fast(struct compose_context *context, uint32_t width, uint32_t height, bool full)
{
	if (context->visible_count != 1 || context->held_count != 1)
		return false;

	struct held_frame *held = &context->held[0];
	struct obs_source_frame *frame = held->frame;
	struct matrix4 *box = &held->box;

	if (!frame || frame->flip || box->x.y != 0.0f || box->y.x != 0.0f || box->x.x <= 0.0f || box->y.y <= 0.0f)
		return false;

	bool is_nv12 = frame->format == VIDEO_FORMAT_NV12;
	bool is_bgra = frame->format == VIDEO_FORMAT_BGRA || frame->format == VIDEO_FORMAT_BGRX;
	if (!is_nv12 && !is_bgra)
		return false;
	if (is_nv12 && frame->full_range != full)
		return false;

	double sx = (double)width / context->base_width;
	double sy = (double)height / context->base_height;
	int64_t x0 = llround(box->t.x * sx) & ~1LL;
	int64_t y0 = llround(box->t.y * sy) & ~1LL;
	int64_t dw = llround(box->x.x * sx) & ~1LL;
	int64_t dh = llround(box->y.y * sy) & ~1LL;
	if (dw < 2 || dh < 2 || x0 < 0 || y0 < 0 || x0 + dw > (int64_t)width || y0 + dh > (int64_t)height)
		return false;

	int64_t cx = held->crop.left & ~1;
	int64_t cy = held->crop.top & ~1;
	int64_t sw = ((int64_t)frame->width - held->crop.left - held->crop.right) & ~1LL;
	int64_t sh = ((int64_t)frame->height - held->crop.top - held->crop.bottom) & ~1LL;
	if (sw < 2 || sh < 2 || cx + sw > (int64_t)frame->width || cy + sh > (int64_t)frame->height)
		return false;

	if (dw != (int64_t)width || dh != (int64_t)height) {
		memset(luma_buffer, full ? 0 : 16, (size_t)width * height);
		memset(chroma_buffer, 128, (size_t)width * (height / 2));
	}

	vImage_Buffer dst_y = {luma_buffer + y0 * width + x0, (vImagePixelCount)dh, (vImagePixelCount)dw, width};
	vImage_Buffer dst_c = {chroma_buffer + (y0 / 2) * width + x0, (vImagePixelCount)(dh / 2),
			       (vImagePixelCount)(dw / 2), width};

	if (is_nv12) {
		vImage_Buffer src_y = {frame->data[0] + cy * frame->linesize[0] + cx, (vImagePixelCount)sh,
				       (vImagePixelCount)sw, frame->linesize[0]};
		vImage_Buffer src_c = {frame->data[1] + (cy / 2) * frame->linesize[1] + cx, (vImagePixelCount)(sh / 2),
				       (vImagePixelCount)(sw / 2), frame->linesize[1]};
		if (vImageScale_Planar8(&src_y, &dst_y, NULL, kvImageNoFlags) != kvImageNoError)
			return false;
		return vImageScale_CbCr8(&src_c, &dst_c, NULL, kvImageNoFlags) == kvImageNoError;
	}

	size_t scaled_stride = (size_t)dw * 4;
	uint8_t *scaled = work_reserve(&scaled_rgba, scaled_stride * (size_t)dh);

	vImage_Buffer src = {frame->data[0] + cy * frame->linesize[0] + cx * 4, (vImagePixelCount)sh,
			     (vImagePixelCount)sw, frame->linesize[0]};
	vImage_Buffer scaled_buffer = {scaled, (vImagePixelCount)dh, (vImagePixelCount)dw, scaled_stride};
	if (vImageScale_ARGB8888(&src, &scaled_buffer, NULL, kvImageNoFlags) != kvImageNoError)
		return false;

	vImage_ARGBToYpCbCr info;
	if (!conversion_info(full, &info))
		return false;

	const uint8_t permute[4] = {3, 2, 1, 0};
	return vImageConvert_ARGB8888To420Yp8_CbCr8(&scaled_buffer, &dst_y, &dst_c, &info, permute,
						     kvImageNoFlags) == kvImageNoError;
}

static bool draw_item(struct held_frame *held, struct compose_context *context, uint32_t width, uint32_t height,
		      bool full, const vImage_YpCbCrToARGB *reverse)
{
	struct obs_source_frame snapshot_frame;
	struct obs_source_frame *frame = held->frame;
	struct matrix4 *box = &held->box;
	bool premultiplied = false;

	if (held->snapshot) {
		memset(&snapshot_frame, 0, sizeof(snapshot_frame));
		snapshot_frame.data[0] = held->snapshot->data;
		snapshot_frame.data[1] = held->snapshot->data_chroma;
		snapshot_frame.linesize[0] = held->snapshot->linesize;
		snapshot_frame.linesize[1] = held->snapshot->linesize_chroma;
		snapshot_frame.width = held->snapshot->width;
		snapshot_frame.height = held->snapshot->height;
		snapshot_frame.format = held->snapshot->format;
		snapshot_frame.full_range = held->snapshot->full_range;
		frame = &snapshot_frame;
		premultiplied = held->snapshot->premultiplied;
	}

	if (!frame || box->x.y != 0.0f || box->y.x != 0.0f || box->x.x == 0.0f || box->y.y == 0.0f)
		return false;

	bool is_nv12 = frame->format == VIDEO_FORMAT_NV12;
	bool is_rgba = frame->format == VIDEO_FORMAT_RGBA;
	bool is_bgra = frame->format == VIDEO_FORMAT_BGRA || is_rgba;
	bool is_bgrx = frame->format == VIDEO_FORMAT_BGRX;
	if (!is_nv12 && !is_bgra && !is_bgrx)
		return false;

	double sx = (double)width / context->base_width;
	double sy = (double)height / context->base_height;

	bool mirror_h = box->x.x < 0.0f;
	bool mirror_v = (box->y.y < 0.0f) != (bool)frame->flip;
	double left = mirror_h ? box->t.x + box->x.x : box->t.x;
	double top_edge = box->y.y < 0.0f ? box->t.y + box->y.y : box->t.y;

	int64_t dw = llround(fabs(box->x.x) * sx) & ~1LL;
	int64_t dh = llround(fabs(box->y.y) * sy) & ~1LL;
	int64_t x0 = llround(left * sx);
	int64_t y0 = llround(top_edge * sy);
	if (dw < 2 || dh < 2 || dw * dh > (int64_t)width * height * 2)
		return false;
	if (x0 >= (int64_t)width || y0 >= (int64_t)height || x0 + dw <= 0 || y0 + dh <= 0)
		return true;

	int64_t cx = held->crop.left & ~1;
	int64_t cy = held->crop.top & ~1;
	int64_t sw = ((int64_t)frame->width - held->crop.left - held->crop.right) & ~1LL;
	int64_t sh = ((int64_t)frame->height - held->crop.top - held->crop.bottom) & ~1LL;
	if (sw < 2 || sh < 2 || cx + sw > (int64_t)frame->width || cy + sh > (int64_t)frame->height)
		return false;

	size_t stride = (size_t)dw * 4;
	uint8_t *rgba = work_reserve(&scaled_rgba, stride * (size_t)dh);
	vImage_Buffer scaled = {rgba, (vImagePixelCount)dh, (vImagePixelCount)dw, stride};

	if (is_nv12) {
		uint8_t *plane_y = work_reserve(&scaled_luma, (size_t)dw * dh);
		uint8_t *plane_c = work_reserve(&scaled_chroma, (size_t)dw * (dh / 2));

		vImage_Buffer src_y = {frame->data[0] + cy * frame->linesize[0] + cx, (vImagePixelCount)sh,
				       (vImagePixelCount)sw, frame->linesize[0]};
		vImage_Buffer src_c = {frame->data[1] + (cy / 2) * frame->linesize[1] + cx, (vImagePixelCount)(sh / 2),
				       (vImagePixelCount)(sw / 2), frame->linesize[1]};
		vImage_Buffer dst_y = {plane_y, (vImagePixelCount)dh, (vImagePixelCount)dw, (size_t)dw};
		vImage_Buffer dst_c = {plane_c, (vImagePixelCount)(dh / 2), (vImagePixelCount)(dw / 2), (size_t)dw};

		if (vImageScale_Planar8(&src_y, &dst_y, NULL, kvImageNoFlags) != kvImageNoError)
			return false;
		if (vImageScale_CbCr8(&src_c, &dst_c, NULL, kvImageNoFlags) != kvImageNoError)
			return false;

		vImage_YpCbCrToARGB info = *reverse;
		if (frame->full_range != full) {
			if (!reverse_info(frame->full_range, &info))
				return false;
		}

		const uint8_t permute[4] = {3, 2, 1, 0};
		if (vImageConvert_420Yp8_CbCr8ToARGB8888(&dst_y, &dst_c, &scaled, &info, permute, 255,
							 kvImageNoFlags) != kvImageNoError)
			return false;
	} else {
		vImage_Buffer src = {frame->data[0] + cy * frame->linesize[0] + cx * 4, (vImagePixelCount)sh,
				     (vImagePixelCount)sw, frame->linesize[0]};
		if (vImageScale_ARGB8888(&src, &scaled, NULL, kvImageNoFlags) != kvImageNoError)
			return false;
		if (is_rgba) {
			const uint8_t swap[4] = {2, 1, 0, 3};
			vImagePermuteChannels_ARGB8888(&scaled, &scaled, swap, kvImageNoFlags);
		}
		if (is_bgrx)
			vImageOverwriteChannelsWithScalar_ARGB8888(255, &scaled, &scaled, 0x8, kvImageNoFlags);
	}

	vImage_Buffer top_buffer = scaled;
	if (mirror_h || mirror_v) {
		uint8_t *mirrored = work_reserve(&mirrored_rgba, stride * (size_t)dh);
		vImage_Buffer reflected = {mirrored, (vImagePixelCount)dh, (vImagePixelCount)dw, stride};
		vImage_Buffer *from = &scaled;
		if (mirror_h) {
			vImageHorizontalReflect_ARGB8888(from, &reflected, kvImageNoFlags);
			from = &reflected;
		}
		if (mirror_v) {
			if (from == &reflected) {
				vImageVerticalReflect_ARGB8888(&reflected, &scaled, kvImageNoFlags);
				top_buffer = scaled;
			} else {
				vImageVerticalReflect_ARGB8888(&scaled, &reflected, kvImageNoFlags);
				top_buffer = reflected;
			}
		} else {
			top_buffer = reflected;
		}
	}

	int64_t clip_x = x0 < 0 ? -x0 : 0;
	int64_t clip_y = y0 < 0 ? -y0 : 0;
	int64_t dest_x = x0 + clip_x;
	int64_t dest_y = y0 + clip_y;
	int64_t visible_w = MIN(dw - clip_x, (int64_t)width - dest_x);
	int64_t visible_h = MIN(dh - clip_y, (int64_t)height - dest_y);
	if (visible_w <= 0 || visible_h <= 0)
		return true;

	vImage_Buffer top = {(uint8_t *)top_buffer.data + clip_y * top_buffer.rowBytes + clip_x * 4,
			     (vImagePixelCount)visible_h, (vImagePixelCount)visible_w, top_buffer.rowBytes};
	vImage_Buffer bottom = {canvas_rgba.data + dest_y * width * 4 + dest_x * 4, (vImagePixelCount)visible_h,
				(vImagePixelCount)visible_w, (size_t)width * 4};

	if (is_bgra && premultiplied) {
		return vImagePremultipliedAlphaBlend_ARGB8888(&top, &bottom, &bottom, kvImageNoFlags) ==
		       kvImageNoError;
	}

	if (is_bgra) {
		return vImageAlphaBlend_ARGB8888(&top, &bottom, &bottom, kvImageNoFlags) ==
		       kvImageNoError;
	}

	for (int64_t row = 0; row < visible_h; row++)
		memcpy((uint8_t *)bottom.data + row * bottom.rowBytes, (uint8_t *)top.data + row * top.rowBytes,
		       (size_t)visible_w * 4);
	return true;
}

static void compose_once(void)
{
	struct obs_video_info ovi;
	if (!obs_get_video_info(&ovi) || ovi.output_format != VIDEO_FORMAT_NV12)
		return;

	uint32_t width = ovi.output_width & ~1u;
	uint32_t height = ovi.output_height & ~1u;
	if (!width || !height || !ovi.base_width || !ovi.base_height || !prepare_buffers(width, height))
		return;

	obs_source_t *program = obs_get_output_source(0);
	if (!program)
		return;

	obs_source_t *scene_source = program;
	obs_source_t *active = NULL;
	if (obs_source_get_type(program) == OBS_SOURCE_TYPE_TRANSITION) {
		active = obs_transition_get_active_source(program);
		if (active)
			scene_source = active;
	}

	@autoreleasepool {
		struct compose_context context;
		memset(&context, 0, sizeof(context));
		context.base_width = ovi.base_width;
		context.base_height = ovi.base_height;
		context.out_width = width;
		context.out_height = height;

		obs_scene_t *scene = obs_scene_from_source(scene_source);
		if (scene)
			obs_scene_enum_items(scene, compose_item, &context);

		bool full = ovi.range == VIDEO_RANGE_FULL;

		uint64_t signature = 1469598103934665603ULL;
		signature = hash_bytes(signature, &scene_source, sizeof(scene_source));
		signature = hash_bytes(signature, &context.held_count, sizeof(context.held_count));
		for (size_t i = 0; i < context.held_count; i++) {
			struct held_frame *held = &context.held[i];
			signature = hash_bytes(signature, &held->snapshot, sizeof(held->snapshot));
			signature = hash_bytes(signature, &held->crop, sizeof(held->crop));
			signature = hash_bytes(signature, &held->box, sizeof(held->box));
		}

		if (context.fresh_count == 0 && have_frame && signature == last_signature) {
			obs_external_video_submit(luma_buffer, width, chroma_buffer, width, width, height);
			goto release;
		}
		last_signature = signature;

		if (compose_fast(&context, width, height, full)) {
			obs_external_video_submit(luma_buffer, width, chroma_buffer, width, width, height);
			have_frame = true;
			goto release;
		}

		size_t canvas_stride = (size_t)width * 4;
		work_reserve(&canvas_rgba, canvas_stride * height);

		vImage_Buffer canvas = {canvas_rgba.data, height, width, canvas_stride};
		Pixel_8888 black = {0, 0, 0, 255};
		vImageBufferFill_ARGB8888(&canvas, black, kvImageNoFlags);

		vImage_YpCbCrToARGB reverse;
		bool have_reverse = reverse_info(full, &reverse);
		for (size_t i = 0; i < context.held_count; i++) {
			if (have_reverse || !context.held[i].frame || context.held[i].frame->format != VIDEO_FORMAT_NV12)
				draw_item(&context.held[i], &context, width, height, full, &reverse);
		}

		vImage_Buffer dst_y = {luma_buffer, height, width, width};
		vImage_Buffer dst_c = {chroma_buffer, height / 2, width / 2, width};

		vImage_ARGBToYpCbCr info;
		if (conversion_info(full, &info)) {
			const uint8_t permute[4] = {3, 2, 1, 0};
			vImageConvert_ARGB8888To420Yp8_CbCr8(&canvas, &dst_y, &dst_c, &info, permute, kvImageNoFlags);
			obs_external_video_submit(luma_buffer, width, chroma_buffer, width, width, height);
			have_frame = true;
		}

release:
		for (size_t i = 0; i < context.held_count; i++) {
			if (context.held[i].snapshot) {
				snapshot_release(context.held[i].snapshot);
				continue;
			}
			obs_source_release_frame(context.held[i].source, context.held[i].frame);
			obs_source_release(context.held[i].source);
		}
	}

	if (active)
		obs_source_release(active);
	obs_source_release(program);
}

static void *compositor_main(void *unused)
{
	UNUSED_PARAMETER(unused);
	os_set_thread_name("ios-compositor");
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

	while (compositor_running) {
		if (!obs_get_external_video_mode()) {
			have_frame = false;
			os_sleep_ms(20);
			continue;
		}

		uint64_t start = os_gettime_ns();
		compose_once();

		uint64_t interval = obs_get_frame_interval_ns();
		uint64_t elapsed = os_gettime_ns() - start;
		if (elapsed < interval)
			os_sleepto_ns(start + interval);
	}

	return NULL;
}

void ios_compositor_start(void)
{
	if (compositor_started)
		return;

	if (!snapshot_callback_added) {
		obs_add_main_rendered_callback(snapshot_pass, NULL);
		snapshot_callback_added = true;
	}

	compositor_running = true;
	compositor_started = pthread_create(&compositor_thread, NULL, compositor_main, NULL) == 0;
}

void ios_compositor_stop(void)
{
	if (!compositor_started)
		return;

	compositor_running = false;
	pthread_join(compositor_thread, NULL);
	compositor_started = false;
}
