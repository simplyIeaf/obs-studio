#import <Accelerate/Accelerate.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ReplayKit/ReplayKit.h>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdatomic.h>
#include <string.h>
#include <time.h>
#include <sys/socket.h>
#include <unistd.h>

#include "../ios-broadcast-protocol.h"
#include "../ios-surface.h"

#define MAX_PENDING_AUDIO 128

@interface SampleHandler : RPBroadcastSampleHandler
@end

@implementation SampleHandler {
	dispatch_queue_t _queue;
	dispatch_queue_t _audioQueue;
	int _fd;
	int _audioFd;
	CFAbsoluteTime _lastAudioAttempt;
	uint32_t _videoSequence;
	uint32_t _audioSequence;
	uint64_t _lastAudioEnd;
	BOOL _audioDiscontinuity;
	CFAbsoluteTime _lastAttempt;
	_Atomic int _connected;
	_Atomic int _busy;
	_Atomic int _pendingAudio;
	_Atomic int _surfaceMode;
	CVPixelBufferRef _inflight;
	uint8_t *_frame;
	size_t _frameCapacity;
	size_t _framePayload;
	struct obs_broadcast_header _frameHeader;
}

- (void)broadcastStartedWithSetupInfo:(NSDictionary<NSString *, NSObject *> *)setupInfo
{
	_fd = -1;
	_audioFd = -1;
	_lastAttempt = 0;
	_lastAudioAttempt = 0;
	_videoSequence = 0;
	_audioSequence = 0;
	_lastAudioEnd = 0;
	_audioDiscontinuity = YES;
	atomic_store(&_connected, 0);
	atomic_store(&_busy, 0);
	atomic_store(&_pendingAudio, 0);
	atomic_store(&_surfaceMode, 1);
	_inflight = NULL;
	_queue = dispatch_queue_create("com.obsproject.studio.broadcast.send",
				       dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
									       QOS_CLASS_USER_INITIATED, 0));
	_audioQueue = dispatch_queue_create("com.obsproject.studio.broadcast.audio",
					    dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
										    QOS_CLASS_USER_INTERACTIVE, 0));
}

- (void)broadcastFinished
{
	if (_queue) {
		dispatch_sync(_queue, ^{
			if (self->_fd >= 0) {
				close(self->_fd);
				self->_fd = -1;
			}
			atomic_store(&self->_connected, 0);
		});
	}

	if (_audioQueue) {
		dispatch_sync(_audioQueue, ^{
			if (self->_audioFd >= 0) {
				close(self->_audioFd);
				self->_audioFd = -1;
			}
		});
	}

	if (_inflight) {
		CVPixelBufferRelease(_inflight);
		_inflight = NULL;
	}

	free(_frame);
	_frame = NULL;
	_frameCapacity = 0;
}

- (int)connectWithRole:(uint32_t)role
{
	int fd = socket(AF_INET, SOCK_STREAM, 0);
	if (fd < 0)
		return -1;

	struct sockaddr_in addr;
	memset(&addr, 0, sizeof(addr));
	addr.sin_family = AF_INET;
	addr.sin_port = htons(OBS_BROADCAST_PORT);
	addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

	if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
		close(fd);
		return -1;
	}

	int one = 1;
	setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
	setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));

	int buffer = role == OBS_BROADCAST_ROLE_AUDIO ? 512 * 1024 : 2 * 1024 * 1024;
	setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &buffer, sizeof(buffer));

	struct timeval timeout = {.tv_sec = 1, .tv_usec = 0};
	setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, sizeof(timeout));

	struct timeval ackTimeout = {.tv_sec = 0, .tv_usec = 300000};
	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &ackTimeout, sizeof(ackTimeout));

	struct obs_broadcast_header hello;
	memset(&hello, 0, sizeof(hello));
	hello.magic = OBS_BROADCAST_MAGIC;
	hello.type = OBS_BROADCAST_HELLO;
	hello.role = role;
	if (send(fd, &hello, sizeof(hello), 0) != (ssize_t)sizeof(hello)) {
		close(fd);
		return -1;
	}

	return fd;
}

- (BOOL)openConnection
{
	if (_fd >= 0)
		return YES;

	int fd = [self connectWithRole:OBS_BROADCAST_ROLE_VIDEO];
	if (fd < 0)
		return NO;

	_fd = fd;
	atomic_store(&_connected, 1);
	return YES;
}

- (BOOL)openAudioConnection
{
	if (_audioFd >= 0)
		return YES;

	CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	if (now - _lastAudioAttempt < 0.5)
		return NO;
	_lastAudioAttempt = now;

	int fd = [self connectWithRole:OBS_BROADCAST_ROLE_AUDIO];
	if (fd < 0)
		return NO;

	_audioFd = fd;
	_audioDiscontinuity = YES;
	return YES;
}

- (BOOL)sendAudioAll:(const void *)data length:(size_t)length
{
	const uint8_t *cursor = data;

	while (length > 0) {
		ssize_t sent = send(_audioFd, cursor, length, 0);
		if (sent <= 0) {
			close(_audioFd);
			_audioFd = -1;
			_audioDiscontinuity = YES;
			return NO;
		}
		cursor += sent;
		length -= (size_t)sent;
	}

	return YES;
}

- (uint64_t)hostTimeNs
{
	return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

- (void)dropConnection
{
	if (_fd >= 0) {
		close(_fd);
		_fd = -1;
	}
	atomic_store(&_connected, 0);
}

- (BOOL)sendAll:(const void *)data length:(size_t)length
{
	const uint8_t *cursor = data;

	while (length > 0) {
		ssize_t sent = send(_fd, cursor, length, 0);
		if (sent <= 0) {
			[self dropConnection];
			return NO;
		}
		cursor += sent;
		length -= (size_t)sent;
	}

	return YES;
}

- (BOOL)readyForFrame
{
	if (atomic_load(&_busy))
		return NO;

	if (atomic_load(&_connected))
		return YES;

	CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
	if (now - _lastAttempt < 1.0)
		return NO;
	_lastAttempt = now;

	atomic_store(&_busy, 1);
	dispatch_async(_queue, ^{
		[self openConnection];
		atomic_store(&self->_busy, 0);
	});
	return NO;
}

- (uint8_t *)frameBuffer:(size_t)size
{
	if (size > _frameCapacity) {
		free(_frame);
		_frame = malloc(size);
		_frameCapacity = _frame ? size : 0;
	}
	return _frame;
}

- (uint64_t)timestampNs:(CMSampleBufferRef)sampleBuffer
{
	CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
	if (!CMTIME_IS_VALID(pts))
		return 0;

	CMTime converted = CMTimeConvertScale(pts, 1000000000, kCMTimeRoundingMethod_Default);
	return converted.value > 0 ? (uint64_t)converted.value : 0;
}

- (void)processSampleBuffer:(CMSampleBufferRef)sampleBuffer withType:(RPSampleBufferType)sampleBufferType
{
	if (sampleBufferType == RPSampleBufferTypeVideo)
		[self handleVideo:sampleBuffer];
	else if (sampleBufferType == RPSampleBufferTypeAudioApp)
		[self handleAudio:sampleBuffer];
}

- (void)handleVideo:(CMSampleBufferRef)sampleBuffer
{
	if (![self readyForFrame])
		return;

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

	uint32_t videoFlags = 0;
	CFTypeRef matrix = CVBufferCopyAttachment(pixels, kCVImageBufferYCbCrMatrixKey, NULL);
	if (matrix) {
		if (CFEqual(matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4))
			videoFlags |= OBS_BROADCAST_VIDEO_MATRIX_601;
		CFRelease(matrix);
	}

	const struct obs_surface_api *surfaceApi = atomic_load(&_surfaceMode) ? obs_surface_get_api() : NULL;
	if (atomic_load(&_surfaceMode) && !surfaceApi)
		atomic_store(&_surfaceMode, 0);

	if (surfaceApi) {
		void *surface = surfaceApi->from_pixel_buffer((void *)pixels);
		if (surface) {
			memset(&_frameHeader, 0, sizeof(_frameHeader));
			_frameHeader.magic = OBS_BROADCAST_MAGIC;
			_frameHeader.type = OBS_BROADCAST_VIDEO;
			_frameHeader.format = format | OBS_BROADCAST_FORMAT_SURFACE;
			_frameHeader.width = (uint32_t)CVPixelBufferGetWidth(pixels);
			_frameHeader.height = (uint32_t)CVPixelBufferGetHeight(pixels);
			_frameHeader.surface_id = surfaceApi->get_id(surface);
			_frameHeader.orientation = orientation;
			_frameHeader.flags = videoFlags;
			uint64_t surfaceTime = [self timestampNs:sampleBuffer];
			_frameHeader.timestamp_low = (uint32_t)(surfaceTime & 0xFFFFFFFFu);
			_frameHeader.timestamp_high = (uint32_t)(surfaceTime >> 32);

			_inflight = CVPixelBufferRetain(pixels);
			atomic_store(&_busy, 1);
			dispatch_async(_queue, ^{
				[self transmitSurface];
				CVPixelBufferRelease(self->_inflight);
				self->_inflight = NULL;
				atomic_store(&self->_busy, 0);
			});
			return;
		}
	}

	CVPixelBufferLockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);

	uint32_t width = (uint32_t)CVPixelBufferGetWidth(pixels);
	uint32_t height = (uint32_t)CVPixelBufferGetHeight(pixels);
	BOOL planar = format != OBS_BROADCAST_FORMAT_BGRA;

	const uint8_t *plane0 = planar ? CVPixelBufferGetBaseAddressOfPlane(pixels, 0) : CVPixelBufferGetBaseAddress(pixels);
	const uint8_t *plane1 = planar ? CVPixelBufferGetBaseAddressOfPlane(pixels, 1) : NULL;
	size_t stride0 = planar ? CVPixelBufferGetBytesPerRowOfPlane(pixels, 0) : CVPixelBufferGetBytesPerRow(pixels);
	size_t stride1 = planar ? CVPixelBufferGetBytesPerRowOfPlane(pixels, 1) : 0;

	int rotation = -1;
	if (orientation == 3)
		rotation = kRotate180DegreesClockwise;
	else if (orientation == 6)
		rotation = kRotate90DegreesCounterClockwise;
	else if (orientation == 8)
		rotation = kRotate90DegreesClockwise;

	BOOL swap = rotation >= 0 && rotation != kRotate180DegreesClockwise;
	uint32_t outWidth = swap ? height : width;
	uint32_t outHeight = swap ? width : height;
	size_t outStride0 = planar ? outWidth : (size_t)outWidth * 4;
	size_t outStride1 = planar ? outWidth : 0;
	size_t size0 = outStride0 * outHeight;
	size_t size1 = planar ? outStride1 * (outHeight / 2) : 0;

	uint8_t *destination = plane0 ? [self frameBuffer:size0 + size1] : NULL;
	if (!destination || (planar && !plane1)) {
		CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);
		return;
	}

	vImage_Buffer src0 = {(void *)plane0, height, width, stride0};
	vImage_Buffer src1 = {(void *)plane1, height / 2, width / 2, stride1};

	if (rotation >= 0) {
		if (planar) {
			vImage_Buffer d0 = {destination, outHeight, outWidth, outStride0};
			vImage_Buffer d1 = {destination + size0, outHeight / 2, outWidth / 2, outStride1};
			vImageRotate90_Planar8(&src0, &d0, (uint8_t)rotation, 0, kvImageNoFlags);
			vImageRotate90_Planar16U(&src1, &d1, (uint8_t)rotation, 0, kvImageNoFlags);
		} else {
			vImage_Buffer d0 = {destination, outHeight, outWidth, outStride0};
			Pixel_8888 background = {0, 0, 0, 0};
			vImageRotate90_ARGB8888(&src0, &d0, (uint8_t)rotation, background, kvImageNoFlags);
		}
	} else {
		for (uint32_t y = 0; y < height; y++)
			memcpy(destination + (size_t)y * outStride0, plane0 + (size_t)y * stride0, outStride0);
		if (planar) {
			for (uint32_t y = 0; y < height / 2; y++)
				memcpy(destination + size0 + (size_t)y * outStride1, plane1 + (size_t)y * stride1,
				       outStride1);
		}
	}

	CVPixelBufferUnlockBaseAddress(pixels, kCVPixelBufferLock_ReadOnly);

	memset(&_frameHeader, 0, sizeof(_frameHeader));
	_frameHeader.magic = OBS_BROADCAST_MAGIC;
	_frameHeader.type = OBS_BROADCAST_VIDEO;
	_frameHeader.format = format;
	_frameHeader.width = outWidth;
	_frameHeader.height = outHeight;
	_frameHeader.stride0 = (uint32_t)outStride0;
	_frameHeader.stride1 = (uint32_t)outStride1;
	_frameHeader.flags = videoFlags;
	uint64_t frameTime = [self timestampNs:sampleBuffer];
	_frameHeader.timestamp_low = (uint32_t)(frameTime & 0xFFFFFFFFu);
	_frameHeader.timestamp_high = (uint32_t)(frameTime >> 32);
	_frameHeader.payload = (uint32_t)(size0 + size1);
	_framePayload = size0 + size1;

	atomic_store(&_busy, 1);
	dispatch_async(_queue, ^{
		[self transmitFrame];
		atomic_store(&self->_busy, 0);
	});
}

- (void)stampVideoHeader
{
	uint64_t sendTime = [self hostTimeNs];
	_frameHeader.send_low = (uint32_t)(sendTime & 0xFFFFFFFFu);
	_frameHeader.send_high = (uint32_t)(sendTime >> 32);
	_frameHeader.sequence = ++_videoSequence;
	_frameHeader.role = OBS_BROADCAST_ROLE_VIDEO;
}

- (void)transmitSurface
{
	if (_fd < 0 && ![self openConnection])
		return;

	[self stampVideoHeader];

	if (![self sendAll:&_frameHeader length:sizeof(_frameHeader)])
		return;

	uint8_t ack = 0;
	ssize_t received = recv(_fd, &ack, 1, 0);

	if (received == 1 && ack == 0)
		atomic_store(&_surfaceMode, 0);
	else if (received <= 0)
		[self dropConnection];
}

- (void)transmitFrame
{
	if (_fd < 0 && ![self openConnection])
		return;

	[self stampVideoHeader];

	if ([self sendAll:&_frameHeader length:sizeof(_frameHeader)])
		[self sendAll:_frame length:_framePayload];
}

- (void)transmitAudioPacket:(NSMutableData *)packet
{
	if (_audioFd < 0 && ![self openAudioConnection])
		return;

	struct obs_broadcast_header *header = packet.mutableBytes;
	uint64_t sendTime = [self hostTimeNs];
	header->send_low = (uint32_t)(sendTime & 0xFFFFFFFFu);
	header->send_high = (uint32_t)(sendTime >> 32);
	header->sequence = ++_audioSequence;
	header->role = OBS_BROADCAST_ROLE_AUDIO;
	if (_audioDiscontinuity) {
		header->flags |= OBS_BROADCAST_FLAG_DISCONTINUITY;
		_audioDiscontinuity = NO;
	}

	[self sendAudioAll:packet.bytes length:packet.length];
}

- (void)handleAudio:(CMSampleBufferRef)sampleBuffer
{
	if (atomic_load(&_pendingAudio) >= MAX_PENDING_AUDIO) {
		dispatch_async(_audioQueue, ^{
			self->_audioDiscontinuity = YES;
		});
		return;
	}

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

	NSMutableData *packet = [NSMutableData dataWithLength:sizeof(struct obs_broadcast_header) + length];
	uint8_t *bytes = packet.mutableBytes;
	uint8_t *payload = bytes + sizeof(struct obs_broadcast_header);

	BOOL bigEndian = (asbd->mFormatFlags & kAudioFormatFlagIsBigEndian) != 0;
	if (bigEndian) {
		size_t width = bits / 8;
		for (size_t i = 0; i + width <= length; i += width) {
			for (size_t b = 0; b < width; b++)
				payload[i + b] = ((const uint8_t *)data)[i + width - 1 - b];
		}
	} else {
		memcpy(payload, data, length);
	}

	struct obs_broadcast_header header;
	memset(&header, 0, sizeof(header));
	header.magic = OBS_BROADCAST_MAGIC;
	header.type = OBS_BROADCAST_AUDIO;
	header.sample_rate = (uint32_t)asbd->mSampleRate;
	header.channels = channels;
	header.bits = bits;
	header.frames = (uint32_t)(length / (bits / 8) / channels);
	if (asbd->mFormatFlags & kAudioFormatFlagIsFloat)
		header.flags |= OBS_BROADCAST_AUDIO_FLOAT;
	if (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved)
		header.flags |= OBS_BROADCAST_AUDIO_PLANAR;
	header.payload = (uint32_t)length;
	uint64_t audioTime = [self timestampNs:sampleBuffer];
	header.timestamp_low = (uint32_t)(audioTime & 0xFFFFFFFFu);
	header.timestamp_high = (uint32_t)(audioTime >> 32);
	uint64_t durationNs = header.sample_rate ? (uint64_t)header.frames * 1000000000ULL / header.sample_rate : 0;
	header.duration_low = (uint32_t)(durationNs & 0xFFFFFFFFu);
	header.duration_high = (uint32_t)(durationNs >> 32);
	memcpy(bytes, &header, sizeof(header));

	if (contiguous)
		CFRelease(contiguous);

	atomic_fetch_add(&_pendingAudio, 1);
	dispatch_async(_audioQueue, ^{
		[self transmitAudioPacket:packet];
		atomic_fetch_sub(&self->_pendingAudio, 1);
	});
}

@end
