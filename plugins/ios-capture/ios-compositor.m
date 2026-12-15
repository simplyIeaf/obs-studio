#import <Accelerate/Accelerate.h>
#import <Foundation/Foundation.h>

#include <math.h>
#include <pthread.h>
#include <pthread/qos.h>

#include <graphics/graphics.h>
#include <graphics/matrix4.h>
#include <graphics/vec4.h>
#include <media-io/video-frame.h>
#include <media-io/video-scaler.h>
#include <util/bmem.h>
#include <util/platform.h>
#include <util/threading.h>

#include "ios-capture.h"

#define MAX_ENTRIES 64
#define MAX_LAYERS 96
#define MAX_DIMENSION 4096
#define SCAN_INTERVAL_NS 500000000ULL
#define WARMUP_NS 1500000000ULL
#define REPORT_INTERVAL_NS 2000000000ULL

enum snap_kind {
	SNAP_PACKED,
	SNAP_NV12,
	SNAP_I420,
};

enum alpha_mode {
	ALPHA_OPAQUE,
	ALPHA_STRAIGHT,
	ALPHA_PREMULTIPLIED,
};

struct snapshot {
	volatile long refs;
	long serial;
	enum snap_kind kind;
	enum alpha_mode alpha;
	bool rgba_order;
	bool full_range;
	bool bt709;
	bool flip;
	uint32_t width;
	uint32_t height;
	uint8_t *plane[3];
	uint32_t stride[3];
};

struct cache_entry {
	obs_weak_source_t *weak;
	struct snapshot *snapshot;
	gs_texrender_t *render;
	gs_stagesurf_t *stage;
	uint32_t stage_width;
	uint32_t stage_height;
	bool seen;
};

struct layer {
	struct snapshot *snapshot;
	struct matrix4 transform;
	struct obs_sceneitem_crop crop;
};

struct collect {
	struct layer layers[MAX_LAYERS];
	size_t count;
	size_t leaves;
	size_t missing;
	size_t fresh;
};

struct collect_param {
	struct collect *collect;
	struct matrix4 parent;
	bool has_parent;
};

struct work {
	uint8_t *data;
	size_t capacity;
};

struct yuv_info {
	bool valid;
	vImage_YpCbCrToARGB to_argb;
	vImage_ARGBToYpCbCr from_argb;
};

struct scaler_cache {
	video_scaler_t *scaler;
	struct video_scale_info src;
	struct video_scale_info dst;
};

static pthread_mutex_t cache_mutex = PTHREAD_MUTEX_INITIALIZER;
static struct cache_entry entries[MAX_ENTRIES];
static size_t entry_count;
static volatile long serial_counter;
static uint64_t last_scan_ns;
static bool seeded;
static bool callback_added;

static pthread_t compositor_thread;
static volatile bool compositor_running;
static bool compositor_started;

static struct work work_scaled;
static struct work work_converted;
static struct work work_reflected;
static struct work work_luma;
static struct work work_cb;
static struct work work_cr;
static struct work work_chroma;
static struct work work_canvas;
static struct work work_rotated;
static struct work work_bgra;

static struct video_frame out_frame;
static enum video_format out_format = VIDEO_FORMAT_NONE;
static uint32_t out_alloc_width;
static uint32_t out_alloc_height;

static struct yuv_info yuv_cache[2][2];
static struct scaler_cache source_scaler;
static struct scaler_cache output_scaler;

static uint64_t last_signature;
static bool have_signature;
static bool submitted_once;
static uint64_t enabled_ns;

static struct {
	uint64_t last_ns;
	unsigned runs;
	unsigned skipped;
	unsigned waiting;
	unsigned no_video;
	unsigned no_scene;
	unsigned fast;
	unsigned general;
	unsigned submit_failed;
	unsigned convert_failed;
	unsigned fresh;
	unsigned layers;
	unsigned missing;
	unsigned unsupported;
} stats;

static uint8_t *work_get(struct work *work, size_t size)
{
	if (size > work->capacity) {
		bfree(work->data);
		work->data = bmalloc(size);
		work->capacity = size;
	}
	return work->data;
}

static void work_free(struct work *work)
{
	bfree(work->data);
	work->data = NULL;
	work->capacity = 0;
}

static void stats_report(void)
{
	uint64_t now = os_gettime_ns();
	if (now - stats.last_ns < REPORT_INTERVAL_NS)
		return;

	if (stats.last_ns) {
		blog(LOG_INFO,
		     "[ios-compositor] runs=%u skipped=%u waiting=%u no_video=%u no_scene=%u fast=%u general=%u "
		     "submit_failed=%u convert_failed=%u fresh=%u layers=%u missing=%u unsupported=%u",
		     stats.runs, stats.skipped, stats.waiting, stats.no_video, stats.no_scene, stats.fast,
		     stats.general, stats.submit_failed, stats.convert_failed, stats.fresh, stats.layers,
		     stats.missing, stats.unsupported);
	}

	memset(&stats, 0, sizeof(stats));
	stats.last_ns = now;
}

static struct snapshot *snapshot_create(enum snap_kind kind, uint32_t width, uint32_t height)
{
	size_t size = 0;
	struct snapshot *snapshot = bzalloc(sizeof(*snapshot));
	snapshot->refs = 1;
	snapshot->serial = os_atomic_inc_long(&serial_counter);
	snapshot->kind = kind;
	snapshot->width = width;
	snapshot->height = height;

	if (kind == SNAP_PACKED) {
		snapshot->stride[0] = width * 4;
		size = (size_t)snapshot->stride[0] * height;
	} else if (kind == SNAP_NV12) {
		snapshot->stride[0] = width;
		snapshot->stride[1] = width;
		size = (size_t)width * height + (size_t)width * (height / 2);
	} else {
		snapshot->stride[0] = width;
		snapshot->stride[1] = width / 2;
		snapshot->stride[2] = width / 2;
		size = (size_t)width * height + 2 * (size_t)(width / 2) * (height / 2);
	}

	uint8_t *base = bmalloc(size);
	snapshot->plane[0] = base;
	if (kind == SNAP_NV12) {
		snapshot->plane[1] = base + (size_t)width * height;
	} else if (kind == SNAP_I420) {
		snapshot->plane[1] = base + (size_t)width * height;
		snapshot->plane[2] = snapshot->plane[1] + (size_t)(width / 2) * (height / 2);
	}
	return snapshot;
}

static void snapshot_release(struct snapshot *snapshot)
{
	if (!snapshot)
		return;

	if (os_atomic_dec_long(&snapshot->refs) == 0) {
		bfree(snapshot->plane[0]);
		bfree(snapshot);
	}
}

static bool frame_is_709(const struct obs_source_frame *frame)
{
	if (frame->color_matrix[0] <= 0.0f)
		return true;
	return frame->color_matrix[2] / frame->color_matrix[0] > 1.47f;
}

static bool frame_has_alpha(enum video_format format)
{
	return format == VIDEO_FORMAT_RGBA || format == VIDEO_FORMAT_BGRA || format == VIDEO_FORMAT_I40A ||
	       format == VIDEO_FORMAT_I42A || format == VIDEO_FORMAT_YUVA || format == VIDEO_FORMAT_AYUV;
}

static void scaler_cache_reset(struct scaler_cache *cache)
{
	if (cache->scaler)
		video_scaler_destroy(cache->scaler);
	memset(cache, 0, sizeof(*cache));
}

static video_scaler_t *scaler_cache_get(struct scaler_cache *cache, const struct video_scale_info *src,
					const struct video_scale_info *dst)
{
	if (cache->scaler && !memcmp(&cache->src, src, sizeof(*src)) && !memcmp(&cache->dst, dst, sizeof(*dst)))
		return cache->scaler;

	scaler_cache_reset(cache);

	video_scaler_t *scaler = NULL;
	if (video_scaler_create(&scaler, dst, src, VIDEO_SCALE_BILINEAR) != VIDEO_SCALER_SUCCESS)
		return NULL;

	cache->scaler = scaler;
	cache->src = *src;
	cache->dst = *dst;
	return scaler;
}

static struct snapshot *snapshot_from_generic(const struct obs_source_frame *frame)
{
	struct video_scale_info src;
	memset(&src, 0, sizeof(src));
	src.format = frame->format;
	src.width = frame->width;
	src.height = frame->height;
	src.range = frame->full_range ? VIDEO_RANGE_FULL : VIDEO_RANGE_PARTIAL;
	src.colorspace = frame_is_709(frame) ? VIDEO_CS_709 : VIDEO_CS_601;

	struct video_scale_info dst;
	memset(&dst, 0, sizeof(dst));
	dst.format = VIDEO_FORMAT_BGRA;
	dst.width = frame->width;
	dst.height = frame->height;
	dst.range = VIDEO_RANGE_FULL;
	dst.colorspace = VIDEO_CS_709;

	video_scaler_t *scaler = scaler_cache_get(&source_scaler, &src, &dst);
	if (!scaler) {
		stats.unsupported++;
		return NULL;
	}

	struct snapshot *snapshot = snapshot_create(SNAP_PACKED, frame->width, frame->height);
	snapshot->alpha = frame_has_alpha(frame->format) ? ALPHA_STRAIGHT : ALPHA_OPAQUE;
	snapshot->full_range = true;
	snapshot->flip = frame->flip;

	uint8_t *output[MAX_AV_PLANES] = {snapshot->plane[0]};
	uint32_t output_linesize[MAX_AV_PLANES] = {snapshot->stride[0]};

	const uint8_t *input[MAX_AV_PLANES];
	uint32_t input_linesize[MAX_AV_PLANES];
	for (size_t i = 0; i < MAX_AV_PLANES; i++) {
		input[i] = frame->data[i];
		input_linesize[i] = frame->linesize[i];
	}

	if (!video_scaler_scale(scaler, output, output_linesize, input, input_linesize)) {
		snapshot_release(snapshot);
		stats.unsupported++;
		return NULL;
	}

	return snapshot;
}

static struct snapshot *snapshot_from_frame(const struct obs_source_frame *frame)
{
	if (!frame->width || !frame->height || !frame->data[0] || frame->width > MAX_DIMENSION ||
	    frame->height > MAX_DIMENSION)
		return NULL;

	enum video_format format = frame->format;

	if (format == VIDEO_FORMAT_BGRA || format == VIDEO_FORMAT_BGRX || format == VIDEO_FORMAT_RGBA) {
		struct snapshot *snapshot = snapshot_create(SNAP_PACKED, frame->width, frame->height);
		snapshot->alpha = format == VIDEO_FORMAT_BGRX ? ALPHA_OPAQUE : ALPHA_STRAIGHT;
		snapshot->rgba_order = format == VIDEO_FORMAT_RGBA;
		snapshot->full_range = true;
		snapshot->flip = frame->flip;

		size_t row = (size_t)frame->width * 4;
		for (uint32_t y = 0; y < frame->height; y++)
			memcpy(snapshot->plane[0] + (size_t)y * snapshot->stride[0],
			       frame->data[0] + (size_t)y * frame->linesize[0], row);
		return snapshot;
	}

	if (format == VIDEO_FORMAT_NV12 && frame->data[1]) {
		uint32_t width = frame->width & ~1u;
		uint32_t height = frame->height & ~1u;
		if (width < 2 || height < 2)
			return NULL;

		struct snapshot *snapshot = snapshot_create(SNAP_NV12, width, height);
		snapshot->alpha = ALPHA_OPAQUE;
		snapshot->full_range = frame->full_range;
		snapshot->bt709 = frame_is_709(frame);
		snapshot->flip = frame->flip;

		for (uint32_t y = 0; y < height; y++)
			memcpy(snapshot->plane[0] + (size_t)y * width, frame->data[0] + (size_t)y * frame->linesize[0],
			       width);
		for (uint32_t y = 0; y < height / 2; y++)
			memcpy(snapshot->plane[1] + (size_t)y * width, frame->data[1] + (size_t)y * frame->linesize[1],
			       width);
		return snapshot;
	}

	if (format == VIDEO_FORMAT_I420 && frame->data[1] && frame->data[2]) {
		uint32_t width = frame->width & ~1u;
		uint32_t height = frame->height & ~1u;
		if (width < 2 || height < 2)
			return NULL;

		struct snapshot *snapshot = snapshot_create(SNAP_I420, width, height);
		snapshot->alpha = ALPHA_OPAQUE;
		snapshot->full_range = frame->full_range;
		snapshot->bt709 = frame_is_709(frame);
		snapshot->flip = frame->flip;

		for (uint32_t y = 0; y < height; y++)
			memcpy(snapshot->plane[0] + (size_t)y * width, frame->data[0] + (size_t)y * frame->linesize[0],
			       width);
		for (uint32_t y = 0; y < height / 2; y++) {
			memcpy(snapshot->plane[1] + (size_t)y * (width / 2),
			       frame->data[1] + (size_t)y * frame->linesize[1], width / 2);
			memcpy(snapshot->plane[2] + (size_t)y * (width / 2),
			       frame->data[2] + (size_t)y * frame->linesize[2], width / 2);
		}
		return snapshot;
	}

	return snapshot_from_generic(frame);
}

static struct cache_entry *entry_find_locked(obs_source_t *source)
{
	for (size_t i = 0; i < entry_count; i++) {
		if (entries[i].weak && obs_weak_source_references_source(entries[i].weak, source))
			return &entries[i];
	}
	return NULL;
}

static struct cache_entry *entry_obtain_locked(obs_source_t *source)
{
	struct cache_entry *entry = entry_find_locked(source);
	if (entry)
		return entry;

	if (entry_count >= MAX_ENTRIES)
		return NULL;

	obs_weak_source_t *weak = obs_source_get_weak_source(source);
	if (!weak)
		return NULL;

	entry = &entries[entry_count++];
	memset(entry, 0, sizeof(*entry));
	entry->weak = weak;
	return entry;
}

static struct snapshot *cache_get(obs_source_t *source)
{
	struct snapshot *snapshot = NULL;

	pthread_mutex_lock(&cache_mutex);
	struct cache_entry *entry = entry_find_locked(source);
	if (entry && entry->snapshot) {
		snapshot = entry->snapshot;
		os_atomic_inc_long(&snapshot->refs);
	}
	pthread_mutex_unlock(&cache_mutex);

	return snapshot;
}

static void cache_put(obs_source_t *source, struct snapshot *snapshot)
{
	struct snapshot *old = NULL;
	bool stored = false;

	pthread_mutex_lock(&cache_mutex);
	struct cache_entry *entry = entry_obtain_locked(source);
	if (entry) {
		old = entry->snapshot;
		entry->snapshot = snapshot;
		stored = true;
	}
	pthread_mutex_unlock(&cache_mutex);

	if (!stored)
		snapshot_release(snapshot);
	snapshot_release(old);
}

static void entry_destroy_resources(struct cache_entry *entry)
{
	if (entry->render)
		gs_texrender_destroy(entry->render);
	if (entry->stage)
		gs_stagesurface_destroy(entry->stage);
	entry->render = NULL;
	entry->stage = NULL;
}

static void capture_source(struct cache_entry *entry, obs_source_t *source, uint32_t width, uint32_t height)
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

	struct snapshot *snapshot = snapshot_create(SNAP_PACKED, width, height);
	snapshot->alpha = ALPHA_PREMULTIPLIED;
	snapshot->full_range = true;
	for (uint32_t y = 0; y < height; y++)
		memcpy(snapshot->plane[0] + (size_t)y * snapshot->stride[0], mapped + (size_t)y * linesize,
		       (size_t)width * 4);

	gs_stagesurface_unmap(entry->stage);

	pthread_mutex_lock(&cache_mutex);
	struct snapshot *old = entry->snapshot;
	entry->snapshot = snapshot;
	pthread_mutex_unlock(&cache_mutex);

	snapshot_release(old);
}

struct scan_param {
	bool force;
};

static bool scan_item(obs_scene_t *scene, obs_sceneitem_t *item, void *param)
{
	UNUSED_PARAMETER(scene);
	struct scan_param *scan = param;

	if (!obs_sceneitem_visible(item))
		return true;

	if (obs_sceneitem_is_group(item)) {
		obs_sceneitem_group_enum_items(item, scan_item, param);
		return true;
	}

	obs_source_t *source = obs_sceneitem_get_source(item);
	if (!source)
		return true;

	uint32_t width = obs_source_get_width(source);
	uint32_t height = obs_source_get_height(source);
	if (!width || !height || width > MAX_DIMENSION || height > MAX_DIMENSION)
		return true;

	pthread_mutex_lock(&cache_mutex);
	struct cache_entry *entry = entry_obtain_locked(source);
	bool has_snapshot = entry && entry->snapshot;
	pthread_mutex_unlock(&cache_mutex);

	if (!entry)
		return true;

	entry->seen = true;
	if (scan->force || !has_snapshot)
		capture_source(entry, source, width, height);
	return true;
}

static void entries_prune(void)
{
	for (size_t i = 0; i < entry_count;) {
		if (entries[i].seen) {
			i++;
			continue;
		}

		struct cache_entry removed = entries[i];

		pthread_mutex_lock(&cache_mutex);
		entries[i] = entries[entry_count - 1];
		entry_count--;
		pthread_mutex_unlock(&cache_mutex);

		entry_destroy_resources(&removed);
		snapshot_release(removed.snapshot);
		obs_weak_source_release(removed.weak);
	}
}

static void snapshot_pass(void *param)
{
	UNUSED_PARAMETER(param);

	if (obs_get_external_video_mode())
		return;

	bool force = obs_external_video_pending();
	uint64_t now = os_gettime_ns();

	if (force) {
		if (seeded)
			return;
		seeded = true;
	} else {
		seeded = false;
		if (now - last_scan_ns < SCAN_INTERVAL_NS)
			return;
	}
	last_scan_ns = now;

	for (size_t i = 0; i < entry_count; i++)
		entries[i].seen = false;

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
		if (scene) {
			struct scan_param scan = {force};
			obs_scene_enum_items(scene, scan_item, &scan);
		}

		if (active)
			obs_source_release(active);
		obs_source_release(program);
	}

	entries_prune();
}

static bool collect_item(obs_scene_t *scene, obs_sceneitem_t *item, void *param)
{
	UNUSED_PARAMETER(scene);
	struct collect_param *context = param;
	struct collect *collect = context->collect;

	if (!obs_sceneitem_visible(item))
		return true;

	struct matrix4 transform;
	obs_sceneitem_get_draw_transform(item, &transform);
	if (context->has_parent) {
		struct matrix4 combined;
		matrix4_mul(&combined, &transform, &context->parent);
		transform = combined;
	}

	if (obs_sceneitem_is_group(item)) {
		struct collect_param child = {collect, transform, true};
		obs_sceneitem_group_enum_items(item, collect_item, &child);
		return true;
	}

	obs_source_t *source = obs_sceneitem_get_source(item);
	if (!source)
		return true;

	collect->leaves++;

	if (obs_source_get_output_flags(source) & OBS_SOURCE_ASYNC_VIDEO) {
		struct obs_source_frame *frame = obs_source_get_frame(source);
		if (frame) {
			struct snapshot *fresh = snapshot_from_frame(frame);
			obs_source_release_frame(source, frame);
			if (fresh) {
				cache_put(source, fresh);
				collect->fresh++;
			}
		}
	}

	struct snapshot *snapshot = cache_get(source);
	if (!snapshot) {
		collect->missing++;
		return true;
	}

	if (collect->count >= MAX_LAYERS) {
		snapshot_release(snapshot);
		return true;
	}

	struct layer *layer = &collect->layers[collect->count++];
	layer->snapshot = snapshot;
	layer->transform = transform;
	obs_sceneitem_get_crop(item, &layer->crop);
	return true;
}

static const struct yuv_info *yuv_get(bool full, bool bt709)
{
	struct yuv_info *info = &yuv_cache[full ? 1 : 0][bt709 ? 1 : 0];
	if (info->valid)
		return info;

	vImage_YpCbCrPixelRange range = full ? (vImage_YpCbCrPixelRange){0, 128, 255, 255, 255, 1, 255, 0}
					     : (vImage_YpCbCrPixelRange){16, 128, 235, 240, 235, 16, 240, 16};

	vImage_Error to_error = vImageConvert_YpCbCrToARGB_GenerateConversion(
		bt709 ? kvImage_YpCbCrToARGBMatrix_ITU_R_709_2 : kvImage_YpCbCrToARGBMatrix_ITU_R_601_4, &range,
		&info->to_argb, kvImage420Yp8_CbCr8, kvImageARGB8888, kvImageNoFlags);
	vImage_Error from_error = vImageConvert_ARGBToYpCbCr_GenerateConversion(
		bt709 ? kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2 : kvImage_ARGBToYpCbCrMatrix_ITU_R_601_4, &range,
		&info->from_argb, kvImageARGB8888, kvImage420Yp8_CbCr8, kvImageNoFlags);

	info->valid = to_error == kvImageNoError && from_error == kvImageNoError;
	return info->valid ? info : NULL;
}

static bool scale_planar(const vImage_Buffer *src, vImage_Buffer *dst)
{
	if (src->width == dst->width && src->height == dst->height) {
		for (vImagePixelCount y = 0; y < dst->height; y++)
			memcpy((uint8_t *)dst->data + y * dst->rowBytes, (const uint8_t *)src->data + y * src->rowBytes,
			       dst->width);
		return true;
	}
	return vImageScale_Planar8(src, dst, NULL, kvImageNoFlags) == kvImageNoError;
}

static bool scale_chroma(const vImage_Buffer *src, vImage_Buffer *dst)
{
	if (src->width == dst->width && src->height == dst->height) {
		for (vImagePixelCount y = 0; y < dst->height; y++)
			memcpy((uint8_t *)dst->data + y * dst->rowBytes, (const uint8_t *)src->data + y * src->rowBytes,
			       dst->width * 2);
		return true;
	}
	return vImageScale_CbCr8(src, dst, NULL, kvImageNoFlags) == kvImageNoError;
}

static bool scale_argb(const vImage_Buffer *src, vImage_Buffer *dst)
{
	if (src->width == dst->width && src->height == dst->height) {
		for (vImagePixelCount y = 0; y < dst->height; y++)
			memcpy((uint8_t *)dst->data + y * dst->rowBytes, (const uint8_t *)src->data + y * src->rowBytes,
			       dst->width * 4);
		return true;
	}
	return vImageScale_ARGB8888(src, dst, NULL, kvImageNoFlags) == kvImageNoError;
}

static void force_opaque(vImage_Buffer *buffer)
{
	for (vImagePixelCount y = 0; y < buffer->height; y++) {
		uint8_t *row = (uint8_t *)buffer->data + y * buffer->rowBytes;
		for (vImagePixelCount x = 0; x < buffer->width; x++)
			row[x * 4] = 255;
	}
}

static void interleave_chroma(const vImage_Buffer *cb, const vImage_Buffer *cr, vImage_Buffer *cbcr)
{
	for (vImagePixelCount y = 0; y < cbcr->height; y++) {
		const uint8_t *u = (const uint8_t *)cb->data + y * cb->rowBytes;
		const uint8_t *v = (const uint8_t *)cr->data + y * cr->rowBytes;
		uint8_t *out = (uint8_t *)cbcr->data + y * cbcr->rowBytes;
		for (vImagePixelCount x = 0; x < cb->width; x++) {
			out[x * 2] = u[x];
			out[x * 2 + 1] = v[x];
		}
	}
}

static bool render_region(const struct snapshot *snapshot, int64_t sx, int64_t sy, int64_t sw, int64_t sh,
			  vImage_Buffer *dst, uint8_t **result_data, enum alpha_mode *result_alpha)
{
	if (snapshot->kind == SNAP_PACKED) {
		vImage_Buffer src = {snapshot->plane[0] + sy * snapshot->stride[0] + sx * 4, (vImagePixelCount)sh,
				     (vImagePixelCount)sw, snapshot->stride[0]};

		size_t size = dst->rowBytes * dst->height;
		uint8_t *first = work_get(&work_scaled, size);
		uint8_t *second = work_get(&work_converted, size);

		vImage_Buffer scaled = {first, dst->height, dst->width, dst->rowBytes};
		vImage_Buffer converted = {second, dst->height, dst->width, dst->rowBytes};

		if (!scale_argb(&src, &scaled))
			return false;

		const uint8_t bgra_map[4] = {3, 2, 1, 0};
		const uint8_t rgba_map[4] = {3, 0, 1, 2};
		if (vImagePermuteChannels_ARGB8888(&scaled, &converted, snapshot->rgba_order ? rgba_map : bgra_map,
						   kvImageNoFlags) != kvImageNoError)
			return false;

		if (snapshot->alpha == ALPHA_OPAQUE) {
			force_opaque(&converted);
			*result_data = second;
			*result_alpha = ALPHA_OPAQUE;
			return true;
		}

		if (snapshot->alpha == ALPHA_STRAIGHT) {
			if (vImagePremultiplyData_ARGB8888(&converted, &scaled, kvImageNoFlags) != kvImageNoError)
				return false;
			*result_data = first;
			*result_alpha = ALPHA_PREMULTIPLIED;
			return true;
		}

		*result_data = second;
		*result_alpha = ALPHA_PREMULTIPLIED;
		return true;
	}

	const struct yuv_info *info = yuv_get(snapshot->full_range, snapshot->bt709);
	if (!info)
		return false;

	size_t width = dst->width;
	size_t height = dst->height;
	uint8_t *luma = work_get(&work_luma, width * height);
	uint8_t *chroma = work_get(&work_chroma, width * (height / 2));

	vImage_Buffer dst_y = {luma, height, width, width};
	vImage_Buffer dst_c = {chroma, height / 2, width / 2, width};

	vImage_Buffer src_y = {snapshot->plane[0] + sy * snapshot->stride[0] + sx, (vImagePixelCount)sh,
			       (vImagePixelCount)sw, snapshot->stride[0]};
	if (!scale_planar(&src_y, &dst_y))
		return false;

	if (snapshot->kind == SNAP_NV12) {
		vImage_Buffer src_c = {snapshot->plane[1] + (sy / 2) * snapshot->stride[1] + sx,
				       (vImagePixelCount)(sh / 2), (vImagePixelCount)(sw / 2), snapshot->stride[1]};
		if (!scale_chroma(&src_c, &dst_c))
			return false;
	} else {
		uint8_t *cb_data = work_get(&work_cb, (width / 2) * (height / 2));
		uint8_t *cr_data = work_get(&work_cr, (width / 2) * (height / 2));
		vImage_Buffer dst_cb = {cb_data, height / 2, width / 2, width / 2};
		vImage_Buffer dst_cr = {cr_data, height / 2, width / 2, width / 2};

		vImage_Buffer src_cb = {snapshot->plane[1] + (sy / 2) * snapshot->stride[1] + sx / 2,
					(vImagePixelCount)(sh / 2), (vImagePixelCount)(sw / 2), snapshot->stride[1]};
		vImage_Buffer src_cr = {snapshot->plane[2] + (sy / 2) * snapshot->stride[2] + sx / 2,
					(vImagePixelCount)(sh / 2), (vImagePixelCount)(sw / 2), snapshot->stride[2]};
		if (!scale_planar(&src_cb, &dst_cb) || !scale_planar(&src_cr, &dst_cr))
			return false;

		interleave_chroma(&dst_cb, &dst_cr, &dst_c);
	}

	uint8_t *argb = work_get(&work_scaled, dst->rowBytes * dst->height);
	vImage_Buffer converted = {argb, dst->height, dst->width, dst->rowBytes};

	const uint8_t identity[4] = {0, 1, 2, 3};
	if (vImageConvert_420Yp8_CbCr8ToARGB8888(&dst_y, &dst_c, &converted, &info->to_argb, identity, 255,
						 kvImageNoFlags) != kvImageNoError)
		return false;

	*result_data = argb;
	*result_alpha = ALPHA_OPAQUE;
	return true;
}

static void blend_onto(const vImage_Buffer *top, const vImage_Buffer *canvas, int64_t x, int64_t y,
		       enum alpha_mode alpha)
{
	vImage_Buffer bottom = {(uint8_t *)canvas->data + y * canvas->rowBytes + x * 4, top->height, top->width,
				canvas->rowBytes};

	if (alpha == ALPHA_OPAQUE) {
		for (vImagePixelCount row = 0; row < top->height; row++)
			memcpy((uint8_t *)bottom.data + row * bottom.rowBytes,
			       (const uint8_t *)top->data + row * top->rowBytes, top->width * 4);
		return;
	}

	vImagePremultipliedAlphaBlend_ARGB8888(top, &bottom, &bottom, kvImageNoFlags);
}

static void draw_axis_aligned(const struct layer *layer, const vImage_Buffer *canvas, int64_t crop_x, int64_t crop_y,
			      int64_t crop_w, int64_t crop_h, float a, float d, float tx, float ty)
{
	const struct snapshot *snapshot = layer->snapshot;
	bool yuv = snapshot->kind != SNAP_PACKED;

	float width_f = a * (float)crop_w;
	float height_f = d * (float)crop_h;
	bool mirror_h = width_f < 0.0f;
	bool mirror_v = (height_f < 0.0f) != snapshot->flip;

	float left = mirror_h ? tx + width_f : tx;
	float top = height_f < 0.0f ? ty + height_f : ty;

	int64_t x0 = llroundf(left);
	int64_t y0 = llroundf(top);
	int64_t x1 = llroundf(left + fabsf(width_f));
	int64_t y1 = llroundf(top + fabsf(height_f));
	int64_t dest_w = x1 - x0;
	int64_t dest_h = y1 - y0;
	if (dest_w <= 0 || dest_h <= 0)
		return;

	int64_t vx0 = x0 < 0 ? 0 : x0;
	int64_t vy0 = y0 < 0 ? 0 : y0;
	int64_t vx1 = x1 > (int64_t)canvas->width ? (int64_t)canvas->width : x1;
	int64_t vy1 = y1 > (int64_t)canvas->height ? (int64_t)canvas->height : y1;
	if (vx1 <= vx0 || vy1 <= vy0)
		return;

	int64_t vis_w = vx1 - vx0;
	int64_t vis_h = vy1 - vy0;

	double u0 = (double)(vx0 - x0) / (double)dest_w;
	double u1 = (double)(vx1 - x0) / (double)dest_w;
	double v0 = (double)(vy0 - y0) / (double)dest_h;
	double v1 = (double)(vy1 - y0) / (double)dest_h;
	if (mirror_h) {
		double swap = 1.0 - u1;
		u1 = 1.0 - u0;
		u0 = swap;
	}
	if (mirror_v) {
		double swap = 1.0 - v1;
		v1 = 1.0 - v0;
		v0 = swap;
	}

	int64_t total_w = snapshot->width;
	int64_t total_h = snapshot->height;
	int64_t sx0 = crop_x + (int64_t)floor(u0 * (double)crop_w);
	int64_t sx1 = crop_x + (int64_t)ceil(u1 * (double)crop_w);
	int64_t sy0 = crop_y + (int64_t)floor(v0 * (double)crop_h);
	int64_t sy1 = crop_y + (int64_t)ceil(v1 * (double)crop_h);

	if (yuv) {
		sx0 &= ~1LL;
		sy0 &= ~1LL;
		sx1 = (sx1 + 1) & ~1LL;
		sy1 = (sy1 + 1) & ~1LL;
	}

	if (sx1 > total_w)
		sx1 = total_w;
	if (sy1 > total_h)
		sy1 = total_h;
	if (sx1 - sx0 < (yuv ? 2 : 1) || sy1 - sy0 < (yuv ? 2 : 1))
		return;

	int64_t buffer_w = yuv ? ((vis_w + 1) & ~1LL) : vis_w;
	int64_t buffer_h = yuv ? ((vis_h + 1) & ~1LL) : vis_h;

	vImage_Buffer target = {NULL, (vImagePixelCount)buffer_h, (vImagePixelCount)buffer_w, (size_t)buffer_w * 4};
	uint8_t *result = NULL;
	enum alpha_mode alpha = ALPHA_OPAQUE;

	work_get(&work_scaled, target.rowBytes * buffer_h);
	work_get(&work_converted, target.rowBytes * buffer_h);
	if (!render_region(snapshot, sx0, sy0, sx1 - sx0, sy1 - sy0, &target, &result, &alpha))
		return;

	vImage_Buffer top_buffer = {result, (vImagePixelCount)vis_h, (vImagePixelCount)vis_w, target.rowBytes};

	if (mirror_h || mirror_v) {
		uint8_t *spare = work_get(&work_reflected, target.rowBytes * buffer_h);
		vImage_Buffer reflected = {spare, (vImagePixelCount)vis_h, (vImagePixelCount)vis_w, target.rowBytes};
		vImage_Buffer intermediate = {work_get(&work_rotated, target.rowBytes * buffer_h),
					      (vImagePixelCount)vis_h, (vImagePixelCount)vis_w, target.rowBytes};

		if (mirror_h && mirror_v) {
			vImageHorizontalReflect_ARGB8888(&top_buffer, &intermediate, kvImageNoFlags);
			vImageVerticalReflect_ARGB8888(&intermediate, &reflected, kvImageNoFlags);
		} else if (mirror_h) {
			vImageHorizontalReflect_ARGB8888(&top_buffer, &reflected, kvImageNoFlags);
		} else {
			vImageVerticalReflect_ARGB8888(&top_buffer, &reflected, kvImageNoFlags);
		}
		top_buffer = reflected;
	}

	blend_onto(&top_buffer, canvas, vx0, vy0, alpha);
}

static void draw_rotated(const struct layer *layer, const vImage_Buffer *canvas, int64_t crop_x, int64_t crop_y,
			 int64_t crop_w, int64_t crop_h, float a, float b, float c, float d, float tx, float ty)
{
	const struct snapshot *snapshot = layer->snapshot;
	bool yuv = snapshot->kind != SNAP_PACKED;

	float det = a * d - b * c;
	if (fabsf(det) < 1e-6f)
		return;

	int64_t src_x = crop_x;
	int64_t src_y = crop_y;
	int64_t src_w = crop_w;
	int64_t src_h = crop_h;
	if (yuv) {
		src_x &= ~1LL;
		src_y &= ~1LL;
		src_w = (src_w + 1) & ~1LL;
		src_h = (src_h + 1) & ~1LL;
		if (src_x + src_w > (int64_t)snapshot->width)
			src_w = (int64_t)snapshot->width - src_x;
		if (src_y + src_h > (int64_t)snapshot->height)
			src_h = (int64_t)snapshot->height - src_y;
		src_w &= ~1LL;
		src_h &= ~1LL;
	}
	if (src_w < 1 || src_h < 1)
		return;

	vImage_Buffer native = {NULL, (vImagePixelCount)src_h, (vImagePixelCount)src_w, (size_t)src_w * 4};
	work_get(&work_scaled, native.rowBytes * src_h);
	work_get(&work_converted, native.rowBytes * src_h);

	uint8_t *result = NULL;
	enum alpha_mode alpha = ALPHA_OPAQUE;
	if (!render_region(snapshot, src_x, src_y, src_w, src_h, &native, &result, &alpha))
		return;

	float corners_x[4] = {tx, tx + a * (float)src_w, tx + c * (float)src_h,
			      tx + a * (float)src_w + c * (float)src_h};
	float corners_y[4] = {ty, ty + b * (float)src_w, ty + d * (float)src_h,
			      ty + b * (float)src_w + d * (float)src_h};

	float min_x = corners_x[0], max_x = corners_x[0], min_y = corners_y[0], max_y = corners_y[0];
	for (int i = 1; i < 4; i++) {
		if (corners_x[i] < min_x)
			min_x = corners_x[i];
		if (corners_x[i] > max_x)
			max_x = corners_x[i];
		if (corners_y[i] < min_y)
			min_y = corners_y[i];
		if (corners_y[i] > max_y)
			max_y = corners_y[i];
	}

	int64_t bx0 = (int64_t)floorf(min_x);
	int64_t by0 = (int64_t)floorf(min_y);
	int64_t bx1 = (int64_t)ceilf(max_x);
	int64_t by1 = (int64_t)ceilf(max_y);
	if (bx0 < 0)
		bx0 = 0;
	if (by0 < 0)
		by0 = 0;
	if (bx1 > (int64_t)canvas->width)
		bx1 = canvas->width;
	if (by1 > (int64_t)canvas->height)
		by1 = canvas->height;
	if (bx1 <= bx0 || by1 <= by0)
		return;

	float inverse = 1.0f / det;
	bool flip = snapshot->flip;
	const uint8_t *pixels = result;
	size_t stride = native.rowBytes;

	for (int64_t y = by0; y < by1; y++) {
		uint8_t *row = (uint8_t *)canvas->data + y * canvas->rowBytes;
		for (int64_t x = bx0; x < bx1; x++) {
			float px = (float)x + 0.5f - tx;
			float py = (float)y + 0.5f - ty;
			float u = (d * px - c * py) * inverse;
			float v = (-b * px + a * py) * inverse;
			if (u < 0.0f || v < 0.0f || u >= (float)src_w || v >= (float)src_h)
				continue;
			if (flip)
				v = (float)src_h - v;

			float fu = u - 0.5f;
			float fv = v - 0.5f;
			int64_t ix = (int64_t)floorf(fu);
			int64_t iy = (int64_t)floorf(fv);
			float wx = fu - (float)ix;
			float wy = fv - (float)iy;

			int64_t ix0 = ix < 0 ? 0 : (ix >= src_w ? src_w - 1 : ix);
			int64_t ix1 = ix + 1 < 0 ? 0 : (ix + 1 >= src_w ? src_w - 1 : ix + 1);
			int64_t iy0 = iy < 0 ? 0 : (iy >= src_h ? src_h - 1 : iy);
			int64_t iy1 = iy + 1 < 0 ? 0 : (iy + 1 >= src_h ? src_h - 1 : iy + 1);

			const uint8_t *p00 = pixels + iy0 * stride + ix0 * 4;
			const uint8_t *p10 = pixels + iy0 * stride + ix1 * 4;
			const uint8_t *p01 = pixels + iy1 * stride + ix0 * 4;
			const uint8_t *p11 = pixels + iy1 * stride + ix1 * 4;

			float sample[4];
			for (int k = 0; k < 4; k++) {
				float top = (float)p00[k] * (1.0f - wx) + (float)p10[k] * wx;
				float bottom = (float)p01[k] * (1.0f - wx) + (float)p11[k] * wx;
				sample[k] = top * (1.0f - wy) + bottom * wy;
			}

			uint8_t *dest = row + x * 4;
			if (alpha == ALPHA_OPAQUE) {
				dest[0] = 255;
				dest[1] = (uint8_t)(sample[1] + 0.5f);
				dest[2] = (uint8_t)(sample[2] + 0.5f);
				dest[3] = (uint8_t)(sample[3] + 0.5f);
				continue;
			}

			float inverse_alpha = 1.0f - sample[0] / 255.0f;
			for (int k = 1; k < 4; k++) {
				float value = sample[k] + (float)dest[k] * inverse_alpha;
				dest[k] = value > 255.0f ? 255 : (uint8_t)(value + 0.5f);
			}
			dest[0] = 255;
		}
	}
}

static void draw_layer(const struct layer *layer, const vImage_Buffer *canvas, float ox, float oy)
{
	const struct snapshot *snapshot = layer->snapshot;

	int64_t total_w = snapshot->width;
	int64_t total_h = snapshot->height;
	int64_t left = layer->crop.left > 0 ? layer->crop.left : 0;
	int64_t right = layer->crop.right > 0 ? layer->crop.right : 0;
	int64_t top = layer->crop.top > 0 ? layer->crop.top : 0;
	int64_t bottom = layer->crop.bottom > 0 ? layer->crop.bottom : 0;

	int64_t crop_w = total_w - left - right;
	int64_t crop_h = total_h - top - bottom;
	if (crop_w <= 0 || crop_h <= 0)
		return;

	float a = layer->transform.x.x * ox;
	float b = layer->transform.x.y * oy;
	float c = layer->transform.y.x * ox;
	float d = layer->transform.y.y * oy;
	float tx = layer->transform.t.x * ox;
	float ty = layer->transform.t.y * oy;

	if (fabsf(b) < 1e-4f && fabsf(c) < 1e-4f)
		draw_axis_aligned(layer, canvas, left, top, crop_w, crop_h, a, d, tx, ty);
	else
		draw_rotated(layer, canvas, left, top, crop_w, crop_h, a, b, c, d, tx, ty);
}

static bool output_ready(enum video_format format, uint32_t width, uint32_t height)
{
	if (out_format == format && out_alloc_width == width && out_alloc_height == height && out_frame.data[0])
		return true;

	video_frame_free(&out_frame);
	video_frame_init(&out_frame, format, width, height);
	out_format = format;
	out_alloc_width = width;
	out_alloc_height = height;
	return out_frame.data[0] != NULL;
}

static bool convert_output(const vImage_Buffer *canvas, enum video_format format, bool full, bool bt709,
			   enum video_colorspace colorspace)
{
	size_t width = canvas->width;
	size_t height = canvas->height;

	if (format == VIDEO_FORMAT_NV12 || format == VIDEO_FORMAT_I420) {
		const struct yuv_info *info = yuv_get(full, bt709);
		if (!info)
			return false;

		const uint8_t identity[4] = {0, 1, 2, 3};

		if (format == VIDEO_FORMAT_NV12) {
			vImage_Buffer dst_y = {out_frame.data[0], height, width, out_frame.linesize[0]};
			vImage_Buffer dst_c = {out_frame.data[1], height / 2, width / 2, out_frame.linesize[1]};
			return vImageConvert_ARGB8888To420Yp8_CbCr8(canvas, &dst_y, &dst_c, &info->from_argb, identity,
								    kvImageNoFlags) == kvImageNoError;
		}

		uint8_t *luma = work_get(&work_luma, width * height);
		uint8_t *chroma = work_get(&work_chroma, width * (height / 2));
		vImage_Buffer dst_y = {luma, height, width, width};
		vImage_Buffer dst_c = {chroma, height / 2, width / 2, width};
		if (vImageConvert_ARGB8888To420Yp8_CbCr8(canvas, &dst_y, &dst_c, &info->from_argb, identity,
							 kvImageNoFlags) != kvImageNoError)
			return false;

		for (size_t y = 0; y < height; y++)
			memcpy(out_frame.data[0] + y * out_frame.linesize[0], luma + y * width, width);
		for (size_t y = 0; y < height / 2; y++) {
			const uint8_t *in = chroma + y * width;
			uint8_t *cb = out_frame.data[1] + y * out_frame.linesize[1];
			uint8_t *cr = out_frame.data[2] + y * out_frame.linesize[2];
			for (size_t x = 0; x < width / 2; x++) {
				cb[x] = in[x * 2];
				cr[x] = in[x * 2 + 1];
			}
		}
		return true;
	}

	if (format == VIDEO_FORMAT_BGRA || format == VIDEO_FORMAT_BGRX || format == VIDEO_FORMAT_RGBA) {
		const uint8_t bgra_map[4] = {3, 2, 1, 0};
		const uint8_t rgba_map[4] = {1, 2, 3, 0};
		vImage_Buffer dst = {out_frame.data[0], height, width, out_frame.linesize[0]};
		return vImagePermuteChannels_ARGB8888(canvas, &dst, format == VIDEO_FORMAT_RGBA ? rgba_map : bgra_map,
						      kvImageNoFlags) == kvImageNoError;
	}

	uint8_t *bgra = work_get(&work_bgra, width * height * 4);
	vImage_Buffer intermediate = {bgra, height, width, width * 4};
	const uint8_t bgra_map[4] = {3, 2, 1, 0};
	if (vImagePermuteChannels_ARGB8888(canvas, &intermediate, bgra_map, kvImageNoFlags) != kvImageNoError)
		return false;

	struct video_scale_info src;
	memset(&src, 0, sizeof(src));
	src.format = VIDEO_FORMAT_BGRA;
	src.width = (uint32_t)width;
	src.height = (uint32_t)height;
	src.range = VIDEO_RANGE_FULL;
	src.colorspace = VIDEO_CS_709;

	struct video_scale_info dst;
	memset(&dst, 0, sizeof(dst));
	dst.format = format;
	dst.width = (uint32_t)width;
	dst.height = (uint32_t)height;
	dst.range = full ? VIDEO_RANGE_FULL : VIDEO_RANGE_PARTIAL;
	dst.colorspace = colorspace;

	video_scaler_t *scaler = scaler_cache_get(&output_scaler, &src, &dst);
	if (!scaler)
		return false;

	const uint8_t *input[MAX_AV_PLANES] = {bgra};
	uint32_t input_linesize[MAX_AV_PLANES] = {(uint32_t)(width * 4)};
	return video_scaler_scale(scaler, out_frame.data, out_frame.linesize, input, input_linesize);
}

static bool submit_frame(enum video_format format, uint32_t width, uint32_t height)
{
	return obs_external_video_submit(format, (const uint8_t *const *)out_frame.data, out_frame.linesize, width,
					 height);
}

static bool compose_fast(const struct collect *collect, enum video_format format, uint32_t width, uint32_t height,
			 float ox, float oy, bool full, bool bt709)
{
	if (format != VIDEO_FORMAT_NV12 || collect->count != 1 || (width & 1) || (height & 1))
		return false;

	const struct layer *layer = &collect->layers[0];
	const struct snapshot *snapshot = layer->snapshot;
	if (snapshot->kind != SNAP_NV12 || snapshot->flip || snapshot->full_range != full || snapshot->bt709 != bt709)
		return false;
	if (layer->crop.left || layer->crop.right || layer->crop.top || layer->crop.bottom)
		return false;

	float a = layer->transform.x.x * ox;
	float b = layer->transform.x.y * oy;
	float c = layer->transform.y.x * ox;
	float d = layer->transform.y.y * oy;
	float tx = layer->transform.t.x * ox;
	float ty = layer->transform.t.y * oy;
	if (fabsf(b) >= 1e-4f || fabsf(c) >= 1e-4f || a <= 0.0f || d <= 0.0f)
		return false;

	if (llroundf(tx) != 0 || llroundf(ty) != 0 || llroundf(tx + a * (float)snapshot->width) != (long long)width ||
	    llroundf(ty + d * (float)snapshot->height) != (long long)height)
		return false;

	if (!output_ready(format, width, height))
		return false;

	vImage_Buffer src_y = {snapshot->plane[0], snapshot->height, snapshot->width, snapshot->stride[0]};
	vImage_Buffer src_c = {snapshot->plane[1], snapshot->height / 2, snapshot->width / 2, snapshot->stride[1]};
	vImage_Buffer dst_y = {out_frame.data[0], height, width, out_frame.linesize[0]};
	vImage_Buffer dst_c = {out_frame.data[1], height / 2, width / 2, out_frame.linesize[1]};

	if (!scale_planar(&src_y, &dst_y) || !scale_chroma(&src_c, &dst_c))
		return false;

	return submit_frame(format, width, height);
}

static uint64_t hash_bytes(uint64_t hash, const void *data, size_t size)
{
	const uint8_t *bytes = data;
	for (size_t i = 0; i < size; i++) {
		hash ^= bytes[i];
		hash *= 1099511628211ULL;
	}
	return hash;
}

static void layers_release(struct collect *collect)
{
	for (size_t i = 0; i < collect->count; i++)
		snapshot_release(collect->layers[i].snapshot);
	collect->count = 0;
}

static void compose_once(bool force)
{
	stats.runs++;

	struct obs_video_info ovi;
	if (!obs_get_video_info(&ovi) || !ovi.output_width || !ovi.output_height || !ovi.base_width ||
	    !ovi.base_height || ovi.output_format == VIDEO_FORMAT_NONE) {
		stats.no_video++;
		return;
	}

	uint32_t out_width = ovi.output_width;
	uint32_t out_height = ovi.output_height;
	uint32_t padded_width = (out_width + 1) & ~1u;
	uint32_t padded_height = (out_height + 1) & ~1u;
	bool full = ovi.range == VIDEO_RANGE_FULL;
	bool bt709 = ovi.colorspace != VIDEO_CS_601;
	float ox = (float)out_width / (float)ovi.base_width;
	float oy = (float)out_height / (float)ovi.base_height;

	static struct collect collect;
	memset(&collect, 0, sizeof(collect));

	obs_source_t *program = obs_get_output_source(0);
	obs_source_t *active = NULL;
	obs_source_t *scene_source = program;

	if (program && obs_source_get_type(program) == OBS_SOURCE_TYPE_TRANSITION) {
		active = obs_transition_get_active_source(program);
		if (active)
			scene_source = active;
	}

	obs_scene_t *scene = scene_source ? obs_scene_from_source(scene_source) : NULL;
	if (scene) {
		struct collect_param param;
		memset(&param, 0, sizeof(param));
		param.collect = &collect;
		obs_scene_enum_items(scene, collect_item, &param);
	} else {
		stats.no_scene++;
	}

	stats.fresh += collect.fresh;
	stats.layers += collect.count;
	stats.missing += collect.missing;

	uint64_t signature = 1469598103934665603ULL;
	signature = hash_bytes(signature, &scene_source, sizeof(scene_source));
	signature = hash_bytes(signature, &out_width, sizeof(out_width));
	signature = hash_bytes(signature, &out_height, sizeof(out_height));
	signature = hash_bytes(signature, &ovi.output_format, sizeof(ovi.output_format));
	signature = hash_bytes(signature, &full, sizeof(full));
	signature = hash_bytes(signature, &bt709, sizeof(bt709));
	signature = hash_bytes(signature, &ovi.base_width, sizeof(ovi.base_width));
	signature = hash_bytes(signature, &ovi.base_height, sizeof(ovi.base_height));
	for (size_t i = 0; i < collect.count; i++) {
		struct layer *layer = &collect.layers[i];
		signature = hash_bytes(signature, &layer->snapshot->serial, sizeof(layer->snapshot->serial));
		signature = hash_bytes(signature, &layer->transform, sizeof(layer->transform));
		signature = hash_bytes(signature, &layer->crop, sizeof(layer->crop));
	}

	bool unchanged = have_signature && signature == last_signature && collect.fresh == 0;
	bool warming = collect.missing > 0 && !submitted_once && os_gettime_ns() - enabled_ns < WARMUP_NS;

	if (!force && unchanged) {
		stats.skipped++;
	} else if (warming) {
		stats.waiting++;
	} else if (!output_ready(ovi.output_format, padded_width, padded_height)) {
		stats.convert_failed++;
	} else if (compose_fast(&collect, ovi.output_format, out_width, out_height, ox, oy, full, bt709)) {
		stats.fast++;
		last_signature = signature;
		have_signature = true;
		submitted_once = true;
	} else {
		stats.general++;

		size_t row_bytes = (size_t)padded_width * 4;
		uint8_t *pixels = work_get(&work_canvas, row_bytes * padded_height);
		vImage_Buffer canvas = {pixels, padded_height, padded_width, row_bytes};
		Pixel_8888 black = {255, 0, 0, 0};
		vImageBufferFill_ARGB8888(&canvas, black, kvImageNoFlags);

		for (size_t i = 0; i < collect.count; i++)
			draw_layer(&collect.layers[i], &canvas, ox, oy);

		if (!convert_output(&canvas, ovi.output_format, full, bt709, ovi.colorspace)) {
			stats.convert_failed++;
		} else if (!submit_frame(ovi.output_format, out_width, out_height)) {
			stats.submit_failed++;
		} else {
			last_signature = signature;
			have_signature = true;
			submitted_once = true;
		}
	}

	layers_release(&collect);

	if (active)
		obs_source_release(active);
	if (program)
		obs_source_release(program);
}

static void *compositor_main(void *unused)
{
	UNUSED_PARAMETER(unused);
	os_set_thread_name("ios-compositor");
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

	bool active = false;

	while (compositor_running) {
		if (!obs_get_external_video_mode()) {
			active = false;
			os_sleep_ms(10);
			continue;
		}

		bool first = !active;
		if (first) {
			active = true;
			have_signature = false;
			submitted_once = false;
			enabled_ns = os_gettime_ns();
			memset(&stats, 0, sizeof(stats));
		}

		if (!first && !obs_external_video_wait(100))
			continue;

		@autoreleasepool {
			compose_once(first);
		}
		stats_report();
	}

	return NULL;
}

void ios_compositor_start(void)
{
	if (compositor_started)
		return;

	if (!callback_added) {
		obs_add_main_rendered_callback(snapshot_pass, NULL);
		callback_added = true;
	}

	compositor_running = true;
	compositor_started = pthread_create(&compositor_thread, NULL, compositor_main, NULL) == 0;
	if (!compositor_started)
		compositor_running = false;
}

void ios_compositor_stop(void)
{
	if (callback_added) {
		obs_remove_main_rendered_callback(snapshot_pass, NULL);
		callback_added = false;
	}

	if (compositor_started) {
		compositor_running = false;
		pthread_join(compositor_thread, NULL);
		compositor_started = false;
	}

	obs_enter_graphics();
	for (size_t i = 0; i < entry_count; i++) {
		entry_destroy_resources(&entries[i]);
		snapshot_release(entries[i].snapshot);
		obs_weak_source_release(entries[i].weak);
	}
	entry_count = 0;
	obs_leave_graphics();

	video_frame_free(&out_frame);
	out_format = VIDEO_FORMAT_NONE;
	scaler_cache_reset(&source_scaler);
	scaler_cache_reset(&output_scaler);

	work_free(&work_scaled);
	work_free(&work_converted);
	work_free(&work_reflected);
	work_free(&work_luma);
	work_free(&work_cb);
	work_free(&work_cr);
	work_free(&work_chroma);
	work_free(&work_canvas);
	work_free(&work_rotated);
	work_free(&work_bgra);
}
