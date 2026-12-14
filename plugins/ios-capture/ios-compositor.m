#import <Accelerate/Accelerate.h>
#import <CoreImage/CoreImage.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>

#include <pthread.h>

#include <graphics/matrix4.h>
#include <util/bmem.h>
#include <util/platform.h>
#include <util/threading.h>
#include <util/darray.h>

#include "ios-capture.h"

#define MAX_HELD_FRAMES 64

struct held_frame {
	obs_source_t *source;
	struct obs_source_frame *frame;
};

static bool have_frame;

struct compose_context {
	struct held_frame held[MAX_HELD_FRAMES];
	size_t held_count;
	size_t wanted_count;
	uint32_t base_width;
	uint32_t base_height;
	uint32_t out_width;
	uint32_t out_height;
};

static CIImage *current_canvas;

static pthread_t compositor_thread;
static volatile bool compositor_running;
static bool compositor_started;

static CIContext *ci_context;
static CVPixelBufferRef canvas_buffer;
static uint32_t canvas_width;
static uint32_t canvas_height;
static uint8_t *luma_buffer;
static uint8_t *chroma_buffer;
static size_t luma_capacity;
static size_t chroma_capacity;

static CIImage *image_for_frame(struct obs_source_frame *frame)
{
	CVPixelBufferRef buffer = NULL;
	CVReturn result;
	bool opaque = false;

	switch (frame->format) {
	case VIDEO_FORMAT_NV12: {
		void *planes[2] = {frame->data[0], frame->data[1]};
		size_t widths[2] = {frame->width, frame->width / 2};
		size_t heights[2] = {frame->height, frame->height / 2};
		size_t strides[2] = {frame->linesize[0], frame->linesize[1]};
		OSType type = frame->full_range ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
						: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
		result = CVPixelBufferCreateWithPlanarBytes(kCFAllocatorDefault, frame->width, frame->height, type,
							    NULL, 0, 2, planes, widths, heights, strides, NULL, NULL,
							    NULL, &buffer);
		break;
	}
	case VIDEO_FORMAT_BGRX:
		opaque = true;
	case VIDEO_FORMAT_BGRA:
		result = CVPixelBufferCreateWithBytes(kCFAllocatorDefault, frame->width, frame->height,
						      kCVPixelFormatType_32BGRA, frame->data[0], frame->linesize[0], NULL,
						      NULL, NULL, &buffer);
		break;
	case VIDEO_FORMAT_RGBA:
		result = CVPixelBufferCreateWithBytes(kCFAllocatorDefault, frame->width, frame->height,
						      kCVPixelFormatType_32RGBA, frame->data[0], frame->linesize[0], NULL,
						      NULL, NULL, &buffer);
		break;
	default:
		return nil;
	}

	if (result != kCVReturnSuccess || !buffer)
		return nil;

	if (frame->format == VIDEO_FORMAT_NV12) {
		CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2,
				      kCVAttachmentMode_ShouldPropagate);
		CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
				      kCVAttachmentMode_ShouldPropagate);
		CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
				      kCVImageBufferTransferFunction_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
	}

	CIImage *image = [CIImage imageWithCVPixelBuffer:buffer options:@{kCIImageColorSpace: [NSNull null]}];
	CVPixelBufferRelease(buffer);

	if (opaque) {
		CIFilter *filter = [CIFilter filterWithName:@"CIColorMatrix"];
		[filter setValue:image forKey:kCIInputImageKey];
		[filter setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:0] forKey:@"inputAVector"];
		[filter setValue:[CIVector vectorWithX:0 Y:0 Z:0 W:1] forKey:@"inputBiasVector"];
		image = filter.outputImage;
	}

	return image;
}

static bool compose_item(obs_scene_t *scene, obs_sceneitem_t *item, void *param)
{
	UNUSED_PARAMETER(scene);
	struct compose_context *context = param;

	if (!obs_sceneitem_visible(item) || obs_sceneitem_is_group(item))
		return true;

	obs_source_t *source = obs_sceneitem_get_source(item);
	if (!source || !(obs_source_get_output_flags(source) & OBS_SOURCE_ASYNC_VIDEO))
		return true;

	context->wanted_count++;

	if (context->held_count >= MAX_HELD_FRAMES)
		return true;

	struct obs_source_frame *frame = obs_source_get_frame(source);
	if (!frame)
		return true;

	obs_source_t *held_source = obs_source_get_ref(source);
	if (!held_source) {
		obs_source_release_frame(source, frame);
		return true;
	}

	context->held[context->held_count].source = held_source;
	context->held[context->held_count].frame = frame;
	context->held_count++;

	CIImage *image = image_for_frame(frame);
	if (image) {
		struct obs_sceneitem_crop crop;
		obs_sceneitem_get_crop(item, &crop);

		CGFloat width = frame->width;
		CGFloat height = frame->height;
		CGRect rect = CGRectMake(crop.left, crop.bottom, width - crop.left - crop.right,
					 height - crop.top - crop.bottom);

		if (rect.size.width >= 1 && rect.size.height >= 1) {
			image = [image imageByCroppingToRect:rect];

			CGAffineTransform t = CGAffineTransformMakeTranslation(-rect.origin.x, -rect.origin.y);
			t = CGAffineTransformConcat(t, CGAffineTransformMakeScale(1.0 / rect.size.width,
										   1.0 / rect.size.height));
			if (!frame->flip) {
				t = CGAffineTransformConcat(t, CGAffineTransformMakeScale(1, -1));
				t = CGAffineTransformConcat(t, CGAffineTransformMakeTranslation(0, 1));
			}

			struct matrix4 box;
			obs_sceneitem_get_box_transform(item, &box);
			CGAffineTransform m = CGAffineTransformMake(box.x.x, box.x.y, box.y.x, box.y.y, box.t.x, box.t.y);
			t = CGAffineTransformConcat(t, m);

			CGFloat sx = (CGFloat)context->out_width / context->base_width;
			CGFloat sy = (CGFloat)context->out_height / context->base_height;
			t = CGAffineTransformConcat(t, CGAffineTransformMakeScale(sx, -sy));
			t = CGAffineTransformConcat(t, CGAffineTransformMakeTranslation(0, context->out_height));

			image = [image imageByApplyingTransform:t];
			current_canvas = [image imageByCompositingOverImage:current_canvas];
		}
	}

	return true;
}

static bool prepare_buffers(uint32_t width, uint32_t height)
{
	if (canvas_buffer && canvas_width == width && canvas_height == height)
		return true;

	if (canvas_buffer) {
		CVPixelBufferRelease(canvas_buffer);
		canvas_buffer = NULL;
	}

	NSDictionary *attributes = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
	if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
				(__bridge CFDictionaryRef)attributes, &canvas_buffer) != kCVReturnSuccess)
		return false;

	canvas_width = width;
	canvas_height = height;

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
		CIImage *black = [[CIImage imageWithColor:[CIColor colorWithRed:0 green:0 blue:0 alpha:1]]
			imageByCroppingToRect:CGRectMake(0, 0, width, height)];

		struct compose_context context;
		memset(&context, 0, sizeof(context));
		context.base_width = ovi.base_width;
		context.base_height = ovi.base_height;
		context.out_width = width;
		context.out_height = height;
		current_canvas = black;

		obs_scene_t *scene = obs_scene_from_source(scene_source);
		if (scene)
			obs_scene_enum_items(scene, compose_item, &context);

		if (!ci_context) {
			ci_context = [CIContext contextWithOptions:@{
				kCIContextUseSoftwareRenderer: @YES,
				kCIContextWorkingColorSpace: [NSNull null],
				kCIContextOutputColorSpace: [NSNull null],
			}];
		}

		bool hold_previous = have_frame && context.wanted_count > 0 && context.held_count == 0;
		if (!hold_previous)
			[ci_context render:current_canvas toCVPixelBuffer:canvas_buffer];
		current_canvas = nil;

		if (hold_previous) {
			obs_external_video_submit(luma_buffer, width, chroma_buffer, width, width, height);
			goto release;
		}

		CVPixelBufferLockBaseAddress(canvas_buffer, kCVPixelBufferLock_ReadOnly);

		vImage_Buffer src = {CVPixelBufferGetBaseAddress(canvas_buffer), height, width,
				     CVPixelBufferGetBytesPerRow(canvas_buffer)};
		vImage_Buffer dst_y = {luma_buffer, height, width, width};
		vImage_Buffer dst_c = {chroma_buffer, height / 2, width / 2, width};

		bool full = ovi.range == VIDEO_RANGE_FULL;
		vImage_YpCbCrPixelRange range = full ? (vImage_YpCbCrPixelRange){0, 128, 255, 255, 255, 1, 255, 0}
						     : (vImage_YpCbCrPixelRange){16, 128, 235, 240, 235, 16, 240, 16};
		vImage_ARGBToYpCbCr info;
		if (vImageConvert_ARGBToYpCbCr_GenerateConversion(kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2, &range, &info,
								  kvImageARGB8888, kvImage420Yp8_CbCr8,
								  kvImageNoFlags) == kvImageNoError) {
			const uint8_t permute[4] = {3, 2, 1, 0};
			vImageConvert_ARGB8888To420Yp8_CbCr8(&src, &dst_y, &dst_c, &info, permute, kvImageNoFlags);
			obs_external_video_submit(luma_buffer, width, chroma_buffer, width, width, height);
			have_frame = true;
		}

		CVPixelBufferUnlockBaseAddress(canvas_buffer, kCVPixelBufferLock_ReadOnly);

release:
		for (size_t i = 0; i < context.held_count; i++) {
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

	while (compositor_running) {
		if (!obs_get_external_video_mode()) {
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
