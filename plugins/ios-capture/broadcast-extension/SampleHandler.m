#import <Accelerate/Accelerate.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <ReplayKit/ReplayKit.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "../ios-broadcast-protocol.h"

@interface SampleHandler : RPBroadcastSampleHandler
@end

@implementation SampleHandler {
	int _fd;
	CFAbsoluteTime _lastAttempt;
	uint8_t *_scratch;
	size_t _scratchSize;
	uint8_t *_scratch2;
	size_t _scratch2Size;
}

- (void)broadcastStartedWithSetupInfo:(NSDictionary<NSString *, NSObject *> *)setupInfo
{
	_fd = -1;
	_lastAttempt = 0;
}

- (void)broadcastFinished
{
	if (_fd >= 0) {
		close(_fd);
		_fd = -1;
	}
	free(_scratch);
	free(_scratch2);
	_scratch = NULL;
	_scratch2 = NULL;
}

- (BOOL)ensureConnection
{
	if (_fd >= 0)
		return YES;

	CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	if (now - _lastAttempt < 1.0)
		return NO;
	_lastAttempt = now;

	int fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd < 0)
		return NO;

	struct sockaddr_in addr;
	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_port = htons(OBS_BROADCAST_PORT);
	addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

	if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
		close(fd);
		return NO;
	}

	int one = 1;
	setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
	setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

	struct timeval timeout = {.tv_sec = 1, .tv_usec = 0};
	setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));

	_fd = fd;
	return YES;
}

- (BOOL)sendAll:(const void *)data length:(size_t)length
{
	const uint8_t *cursor = data;

	while (length > 0) {
		ssize_t sent = send(_fd, cursor, length, 0);
		if (sent <= 0) {
			close(_fd);
			_fd = -1;
			return NO;
		}
		cursor += sent;
		length -= (size_t)sent;
	}

	return YES;
}

- (uint8_t *)scratch:(size_t)size
{
	if (size > _scratchSize) {
		free(_scratch);
		_scratch = malloc(size);
		_scratchSize = _scratch ? size : 0;
	}
	return _scratch;
}

- (uint8_t *)scratch2:(size_t)size
{
	if (size > _scratch2Size) {
		free(_scratch2);
		_scratch2 = malloc(size);
		_scratch2Size = _scratch2 ? size : 0;
	}
	return _scratch2;
}

- (void)processSampleBuffer:(CMSampleBufferRef)sampleBuffer withType:(RPSampleBufferType)sampleBufferType
{
	if (![self ensureConnection])
		return;

	if (sampleBufferType == RPSampleBufferTypeVideo)
		[self sendVideo:sampleBuffer];
	else if (sampleBufferType == RPSampleBufferTypeAudioApp)
		[self sendAudio:sampleBuffer];
}

- (void)sendVideo:(CMSampleBufferRef)sampleBuffer
{
	CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sampleBuffer);
	if (!pixels)
		return;

	OSType type = CVPixelBufferGetPixelFormatType(pixels);
	uint32_t format;
	if (type == kCVPixelFormatType_32BGRA)
		format = OBS_BROADCAST_FORMAT_BGRA;
	else if (type == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
		format = OBS_BROADCAST_FORMAT_NV12_FULL;
	else if (type == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
		format = OBS_BROADCAST_FORMAT_NV12_VIDEO;
	else
		return;

	CFNumberRef orientationRef =
		CMGetAttachment(sampleBuffer, (__bridge CFStringRef)RPVideoSampleOrientationKey, NULL);
	uint32_t orientation = 1;
	if (orientationRef)
		CFNumberGetValue(orientationRef, kCFNumberSInt32Type, &orientation);

	CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);

	uint32_t width = (uint32_t)CVPixelBufferGetWidth(pixels);
	uint32_t height = (uint32_t)CVPixelBufferGetHeight(pixels);
	BOOL planar = format != OBS_BROADCAST_FORMAT_BGRA;

	const uint8_t *plane0 = planar ? CVPixelBufferGetBaseAddressOfPlane(pixels, 0) : CVPixelBufferGetBaseAddress(pixels);
	const uint8_t *plane1 = planar ? CVPixelBufferGetBaseAddressOfPlane(pixels, 1) : NULL;
	size_t stride0 = planar ? CVPixelBufferGetBytesPerRowOfPlane(pixels, 0) : CVPixelBufferGetBytesPerRow(pixels);
	size_t stride1 = planar ? CVPixelBufferGetBytesPerRowOfPlane(pixels, 1) : 0;

	vImage_Buffer src0 = {(void *)plane0, height, width, stride0};
	vImage_Buffer src1 = {(void *)plane1, height / 2, width / 2, stride1};

	int rotation = -1;
	if (orientation == 3)
		rotation = kRotate180DegreesClockwise;
	else if (orientation == 6)
		rotation = kRotate90DegreesClockwise;
	else if (orientation == 8)
		rotation = kRotate90DegreesCounterClockwise;

	uint32_t outWidth = width;
	uint32_t outHeight = height;
	const uint8_t *out0 = plane0;
	const uint8_t *out1 = plane1;
	size_t outStride0 = stride0;
	size_t outStride1 = stride1;

	if (rotation >= 0) {
		BOOL swap = rotation != kRotate180DegreesClockwise;
		outWidth = swap ? height : width;
		outHeight = swap ? width : height;

		if (planar) {
			outStride0 = outWidth;
			outStride1 = outWidth;
			uint8_t *dst0 = [self scratch:outStride0 * outHeight];
			uint8_t *dst1 = [self scratch2:outStride1 * (outHeight / 2)];
			if (!dst0 || !dst1) {
				CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
				return;
			}

			vImage_Buffer d0 = {dst0, outHeight, outWidth, outStride0};
			vImage_Buffer d1 = {dst1, outHeight / 2, outWidth / 2, outStride1};
			uint8_t bg = 0;
			vImageRotate90_Planar8(&src0, &d0, (uint8_t)rotation, bg, kvImageNoFlags);
			vImageRotate90_Planar16U(&src1, &d1, (uint8_t)rotation, 0, kvImageNoFlags);
			out0 = dst0;
			out1 = dst1;
		} else {
			outStride0 = (size_t)outWidth * 4;
			uint8_t *dst0 = [self scratch:outStride0 * outHeight];
			if (!dst0) {
				CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
				return;
			}

			vImage_Buffer d0 = {dst0, outHeight, outWidth, outStride0};
			Pixel_8888 bg = {0, 0, 0, 0};
			vImageRotate90_ARGB8888(&src0, &d0, (uint8_t)rotation, bg, kvImageNoFlags);
			out0 = dst0;
		}
	}

	struct obs_broadcast_header header;
	memset(&header, 0, sizeof(header));
	header.magic = OBS_BROADCAST_MAGIC;
	header.type = OBS_BROADCAST_VIDEO;
	header.format = format;
	header.width = outWidth;
	header.height = outHeight;
	header.stride0 = (uint32_t)outStride0;
	header.stride1 = (uint32_t)outStride1;

	size_t size0 = outStride0 * outHeight;
	size_t size1 = planar ? outStride1 * (outHeight / 2) : 0;
	header.payload = (uint32_t)(size0 + size1);

	if ([self sendAll:&header length:sizeof(header)] && [self sendAll:out0 length:size0] && size1)
		[self sendAll:out1 length:size1];

	CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
}

- (void)sendAudio:(CMSampleBufferRef)sampleBuffer
{
	CMFormatDescriptionRef description = CMSampleBufferGetFormatDescription(sampleBuffer);
	const AudioStreamBasicDescription *asbd =
		description ? CMAudioFormatDescriptionGetStreamBasicDescription(description) : NULL;
	if (!asbd || asbd->mFormatID != kAudioFormatLinearPCM)
		return;

	uint32_t channels = asbd->mChannelsPerFrame;
	uint32_t bits = asbd->mBitsPerChannel;
	if (channels < 1 || channels > 2 || (bits != 16 && bits != 32))
		return;

	CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sampleBuffer);
	if (!block)
		return;

	size_t length = 0;
	char *data = NULL;
	CMBlockBufferRef contiguous = NULL;

	if (!CMBlockBufferIsRangeContiguous(block, 0, 0)) {
		if (CMBlockBufferCreateContiguous(kCFAllocatorDefault, block, kCFAllocatorDefault, NULL, 0, 0, 0,
						  &contiguous) != kCMBlockBufferNoErr)
			return;
		block = contiguous;
	}

	if (CMBlockBufferGetDataPointer(block, 0, NULL, &length, &data) != kCMBlockBufferNoErr || !data || !length) {
		if (contiguous)
			CFRelease(contiguous);
		return;
	}

	const uint8_t *payload = (const uint8_t *)data;
	BOOL bigEndian = (asbd->mFormatFlags & kAudioFormatFlagIsBigEndian) != 0;

	if (bigEndian) {
		uint8_t *swapped = [self scratch:length];
		if (!swapped) {
			if (contiguous)
				CFRelease(contiguous);
			return;
		}
		size_t width = bits / 8;
		for (size_t i = 0; i + width <= length; i += width) {
			for (size_t b = 0; b < width; b++)
				swapped[i + b] = payload[i + width - 1 - b];
		}
		payload = swapped;
	}

	struct obs_broadcast_header header;
	memset(&header, 0, sizeof(header));
	header.magic = OBS_BROADCAST_MAGIC;
	header.type = OBS_BROADCAST_AUDIO;
	header.sample_rate = (uint32_t)asbd->mSampleRate;
	header.channels = channels;
	header.bits = bits;
	header.frames = (uint32_t)(length / (bits / 8) / channels);
	header.flags = 0;
	if (asbd->mFormatFlags & kAudioFormatFlagIsFloat)
		header.flags |= OBS_BROADCAST_AUDIO_FLOAT;
	if (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved)
		header.flags |= OBS_BROADCAST_AUDIO_PLANAR;
	header.payload = (uint32_t)length;

	if ([self sendAll:&header length:sizeof(header)])
		[self sendAll:payload length:length];

	if (contiguous)
		CFRelease(contiguous);
}

@end
