#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>

#include <mach/mach_time.h>

#include <util/platform.h>

#include "ios-capture.h"

@interface IOSAudioInput : NSObject
@property(nonatomic, assign) obs_source_t *source;
@property(nonatomic, strong) AVAudioEngine *engine;
@property(nonatomic, assign) BOOL running;
@property(nonatomic, assign) BOOL stopped;
- (instancetype)initWithSource:(obs_source_t *)source;
- (void)start;
- (void)stop;
@end

@implementation IOSAudioInput

- (instancetype)initWithSource:(obs_source_t *)source
{
	self = [super init];
	if (self) {
		_source = source;
	}
	return self;
}

- (void)start
{
	AVAudioSession *session = [AVAudioSession sharedInstance];

	switch (session.recordPermission) {
	case AVAudioSessionRecordPermissionGranted:
		[self startEngine];
		break;
	case AVAudioSessionRecordPermissionUndetermined: {
		[session requestRecordPermission:^(BOOL granted) {
			if (granted)
				[self startEngine];
			else
				blog(LOG_WARNING, "[ios-capture] microphone permission was not granted");
		}];
		break;
	}
	default:
		blog(LOG_WARNING, "[ios-capture] microphone permission is denied, enable it in Settings");
		break;
	}
}

- (void)startEngine
{
	@synchronized(self) {
		if (self.stopped || self.running)
			return;

		NSError *error = nil;
		AVAudioSession *session = [AVAudioSession sharedInstance];
		[session setCategory:AVAudioSessionCategoryPlayAndRecord
				mode:AVAudioSessionModeDefault
			     options:AVAudioSessionCategoryOptionMixWithOthers | AVAudioSessionCategoryOptionDefaultToSpeaker |
				     AVAudioSessionCategoryOptionAllowBluetooth
			       error:&error];
		if (error) {
			blog(LOG_WARNING, "[ios-capture] audio session category failed: %s",
			     error.localizedDescription.UTF8String);
			error = nil;
		}
		[session setPreferredSampleRate:48000 error:nil];
		[session setPreferredIOBufferDuration:0.01 error:nil];
		[session setActive:YES error:&error];
		if (error) {
			blog(LOG_WARNING, "[ios-capture] audio session activation failed: %s",
			     error.localizedDescription.UTF8String);
			return;
		}

		AVAudioEngine *engine = [[AVAudioEngine alloc] init];
		AVAudioInputNode *input = engine.inputNode;
		AVAudioFormat *format = [input outputFormatForBus:0];
		if (format.sampleRate <= 0 || format.channelCount == 0) {
			blog(LOG_WARNING, "[ios-capture] no audio input available");
			return;
		}

		__weak IOSAudioInput *weakSelf = self;
		[input installTapOnBus:0
			    bufferSize:1024
				format:format
				 block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
					 IOSAudioInput *strongSelf = weakSelf;
					 if (strongSelf)
						 [strongSelf deliver:buffer when:when];
				 }];

		[engine prepare];
		if (![engine startAndReturnError:&error]) {
			blog(LOG_WARNING, "[ios-capture] audio engine failed to start: %s",
			     error.localizedDescription.UTF8String);
			[input removeTapOnBus:0];
			return;
		}

		self.engine = engine;
		self.running = YES;
	}
}

static uint64_t host_time_to_ns(uint64_t host_time)
{
	static mach_timebase_info_data_t timebase;
	if (!timebase.denom)
		mach_timebase_info(&timebase);

	return host_time * timebase.numer / timebase.denom;
}

- (void)deliver:(AVAudioPCMBuffer *)buffer when:(AVAudioTime *)when
{
	if (!buffer.floatChannelData || buffer.frameLength == 0)
		return;

	uint32_t channels = (uint32_t)buffer.format.channelCount;
	uint32_t rate = (uint32_t)buffer.format.sampleRate;

	struct obs_source_audio audio = {0};
	audio.frames = buffer.frameLength;
	audio.samples_per_sec = rate;
	audio.format = AUDIO_FORMAT_FLOAT_PLANAR;
	audio.speakers = channels == 1 ? SPEAKERS_MONO : SPEAKERS_STEREO;
	uint64_t now = os_gettime_ns();
	uint64_t duration = util_mul_div64(buffer.frameLength, 1000000000ULL, rate);
	audio.timestamp = now > duration ? now - duration : now;

	if (when && when.isHostTimeValid) {
		uint64_t captured = host_time_to_ns(when.hostTime);
		uint64_t difference = captured > now ? captured - now : now - captured;
		if (difference < 1500000000ULL)
			audio.timestamp = captured;
	}

	if (buffer.format.isInterleaved) {
		return;
	}

	audio.data[0] = (const uint8_t *)buffer.floatChannelData[0];
	if (channels > 1)
		audio.data[1] = (const uint8_t *)buffer.floatChannelData[1];

	obs_source_output_audio(self.source, &audio);
}

- (void)stop
{
	@synchronized(self) {
		self.stopped = YES;
		if (self.running) {
			[self.engine.inputNode removeTapOnBus:0];
			[self.engine stop];
			self.engine = nil;
			self.running = NO;
		}
	}
}

@end

static const char *input_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("IOSInputCapture");
}

static void *input_create(obs_data_t *settings, obs_source_t *source)
{
	UNUSED_PARAMETER(settings);
	IOSAudioInput *input = [[IOSAudioInput alloc] initWithSource:source];
	void *data = (void *)CFBridgingRetain(input);
	[input start];
	return data;
}

static void input_destroy(void *data)
{
	IOSAudioInput *input = CFBridgingRelease(data);
	[input stop];
}

struct obs_source_info ios_input_audio_info = {
	.id = "ios_input_capture",
	.type = OBS_SOURCE_TYPE_INPUT,
	.output_flags = OBS_SOURCE_AUDIO | OBS_SOURCE_DO_NOT_DUPLICATE,
	.get_name = input_name,
	.create = input_create,
	.destroy = input_destroy,
	.icon_type = OBS_ICON_TYPE_AUDIO_INPUT,
};
