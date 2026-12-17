#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#include <stdio.h>

#include <util/platform.h>

#include "ios-capture.h"

@interface IOSCamera : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@property(nonatomic, assign) obs_source_t *source;
@property(nonatomic, strong) AVCaptureSession *session;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, copy) NSString *deviceID;
@property(nonatomic, copy) NSString *preset;
@property(nonatomic, assign) int rotation;
@property(nonatomic, assign) BOOL mirror;
@property(nonatomic, assign) BOOL stopped;
@property(nonatomic, strong) dispatch_source_t watchdog;
@property(nonatomic, strong) NSMutableArray *observers;
- (instancetype)initWithSource:(obs_source_t *)source;
- (void)applySettings:(obs_data_t *)settings;
- (void)restart;
- (void)shutdown;
@end

static NSString *preset_for_resolution(const char *res)
{
	if (!res)
		return AVCaptureSessionPreset1280x720;
	if (strcmp(res, "640x480") == 0)
		return AVCaptureSessionPreset640x480;
	if (strcmp(res, "1920x1080") == 0)
		return AVCaptureSessionPreset1920x1080;
	if (strcmp(res, "3840x2160") == 0)
		return AVCaptureSessionPreset3840x2160;
	return AVCaptureSessionPreset1280x720;
}

static AVCaptureVideoOrientation orientation_for_rotation(int rotation)
{
	switch (rotation) {
	case 90:
		return AVCaptureVideoOrientationPortrait;
	case 180:
		return AVCaptureVideoOrientationLandscapeLeft;
	case 270:
		return AVCaptureVideoOrientationPortraitUpsideDown;
	default:
		return AVCaptureVideoOrientationLandscapeRight;
	}
}

static NSArray<AVCaptureDevice *> *camera_devices(void)
{
	NSMutableArray<AVCaptureDeviceType> *types = [NSMutableArray arrayWithObjects:
		AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeBuiltInUltraWideCamera,
		AVCaptureDeviceTypeBuiltInTelephotoCamera, nil];
	if (@available(iOS 17.0, *))
		[types addObject:AVCaptureDeviceTypeExternal];
	AVCaptureDeviceDiscoverySession *discovery =
		[AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:types
								       mediaType:AVMediaTypeVideo
									position:AVCaptureDevicePositionUnspecified];
	return discovery.devices;
}

@implementation IOSCamera

- (instancetype)initWithSource:(obs_source_t *)source
{
	self = [super init];
	if (self) {
		_source = source;
		_queue = dispatch_queue_create("com.obsproject.studio.camera", DISPATCH_QUEUE_SERIAL);
		_preset = AVCaptureSessionPreset1280x720;
	}
	return self;
}

- (void)applySettings:(obs_data_t *)settings
{
	const char *device = obs_data_get_string(settings, "camera");
	self.deviceID = device && *device ? [NSString stringWithUTF8String:device] : nil;
	self.preset = preset_for_resolution(obs_data_get_string(settings, "resolution"));
	self.rotation = (int)obs_data_get_int(settings, "rotation");
	self.mirror = obs_data_get_bool(settings, "mirror");
}

- (void)restart
{
	AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];

	if (status == AVAuthorizationStatusNotDetermined) {
		[AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo
					 completionHandler:^(BOOL granted) {
						 if (granted)
							 [self configure];
						 else
							 blog(LOG_WARNING, "[ios-capture] camera permission was not granted");
					 }];
		return;
	}

	if (status != AVAuthorizationStatusAuthorized) {
		blog(LOG_WARNING, "[ios-capture] camera permission is denied, enable it in Settings");
		return;
	}

	[self configure];
}

- (void)configure
{
	dispatch_async(self.queue, ^{
		if (self.stopped)
			return;

		if (self.session) {
			[self.session stopRunning];
			self.session = nil;
		}

		AVCaptureDevice *device = nil;
		if (self.deviceID)
			device = [AVCaptureDevice deviceWithUniqueID:self.deviceID];
		if (!device)
			device = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
		if (!device) {
			blog(LOG_WARNING, "[ios-capture] no camera available");
			return;
		}

		NSError *error = nil;
		AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:&error];
		if (!input) {
			blog(LOG_WARNING, "[ios-capture] camera input failed: %s", error.localizedDescription.UTF8String);
			return;
		}

		AVCaptureSession *session = [[AVCaptureSession alloc] init];
		if (@available(iOS 16.0, *)) {
			if (session.isMultitaskingCameraAccessSupported)
				session.multitaskingCameraAccessEnabled = YES;
		}
		[session beginConfiguration];

		if ([session canSetSessionPreset:self.preset])
			session.sessionPreset = self.preset;

		if ([session canAddInput:input])
			[session addInput:input];

		AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
		output.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};
		output.alwaysDiscardsLateVideoFrames = YES;
		[output setSampleBufferDelegate:self queue:self.queue];

		if ([session canAddOutput:output])
			[session addOutput:output];

		AVCaptureConnection *connection = [output connectionWithMediaType:AVMediaTypeVideo];
		if (connection) {
			if (connection.isVideoOrientationSupported)
				connection.videoOrientation = orientation_for_rotation(self.rotation);
			if (connection.isVideoMirroringSupported) {
				connection.automaticallyAdjustsVideoMirroring = NO;
				connection.videoMirrored = self.mirror;
			}
		}

		[session commitConfiguration];
		self.session = session;
		[session startRunning];
		[self installRecovery:session];
	});
}

- (void)resumeIfNeeded
{
	if (self.stopped)
		return;

	AVCaptureSession *session = self.session;
	if (!session || session.isRunning)
		return;

	if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground &&
	    !session.isMultitaskingCameraAccessEnabled)
		return;

	[session startRunning];
}

- (void)installRecovery:(AVCaptureSession *)session
{
	if (self.watchdog)
		return;

	__weak IOSCamera *weak = self;
	NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
	self.observers = [NSMutableArray array];

	void (^resume)(NSNotification *) = ^(NSNotification *note) {
		IOSCamera *camera = weak;
		if (!camera)
			return;
		dispatch_async(camera.queue, ^{
			[camera resumeIfNeeded];
		});
	};

	[self.observers addObject:[center addObserverForName:AVCaptureSessionInterruptionEndedNotification
						      object:nil
						       queue:nil
						  usingBlock:resume]];
	[self.observers addObject:[center addObserverForName:AVCaptureSessionRuntimeErrorNotification
						      object:nil
						       queue:nil
						  usingBlock:resume]];
	[self.observers addObject:[center addObserverForName:UIApplicationDidBecomeActiveNotification
						      object:nil
						       queue:nil
						  usingBlock:resume]];

	dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
	dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC,
				  NSEC_PER_SEC / 2);
	dispatch_source_set_event_handler(timer, ^{
		[weak resumeIfNeeded];
	});
	dispatch_resume(timer);
	self.watchdog = timer;
}

- (void)captureOutput:(AVCaptureOutput *)output
	didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
	       fromConnection:(AVCaptureConnection *)connection
{
	if (self.stopped)
		return;

	CVImageBufferRef buffer = CMSampleBufferGetImageBuffer(sampleBuffer);
	if (!buffer)
		return;

	CVPixelBufferLockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);

	struct obs_source_frame frame = {0};
	frame.data[0] = CVPixelBufferGetBaseAddress(buffer);
	frame.linesize[0] = (uint32_t)CVPixelBufferGetBytesPerRow(buffer);
	frame.width = (uint32_t)CVPixelBufferGetWidth(buffer);
	frame.height = (uint32_t)CVPixelBufferGetHeight(buffer);
	frame.format = VIDEO_FORMAT_BGRA;
	frame.timestamp = os_gettime_ns();
	frame.full_range = true;

	if (frame.data[0])
		obs_source_output_video(self.source, &frame);

	CVPixelBufferUnlockBaseAddress(buffer, kCVPixelBufferLock_ReadOnly);
}

- (void)shutdown
{
	self.stopped = YES;

	if (self.watchdog) {
		dispatch_source_cancel(self.watchdog);
		self.watchdog = nil;
	}
	for (id observer in self.observers)
		[NSNotificationCenter.defaultCenter removeObserver:observer];
	self.observers = nil;

	AVCaptureSession *session = self.session;
	self.session = nil;
	if (session) {
		dispatch_async(self.queue, ^{
			[session stopRunning];
		});
	}
}

@end

static const char *camera_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("IOSCamera");
}

static void *camera_create(obs_data_t *settings, obs_source_t *source)
{
	IOSCamera *camera = [[IOSCamera alloc] initWithSource:source];
	[camera applySettings:settings];
	void *data = (void *)CFBridgingRetain(camera);
	[camera restart];
	return data;
}

static void camera_destroy(void *data)
{
	IOSCamera *camera = CFBridgingRelease(data);
	[camera shutdown];
}

static void camera_update(void *data, obs_data_t *settings)
{
	IOSCamera *camera = (__bridge IOSCamera *)data;
	[camera applySettings:settings];
	[camera restart];
}

static void camera_defaults(obs_data_t *settings)
{
	obs_data_set_default_string(settings, "camera", "");
	obs_data_set_default_string(settings, "resolution", "1280x720");
	obs_data_set_default_int(settings, "rotation", 0);
	obs_data_set_default_bool(settings, "mirror", false);
}

static bool camera_restart(obs_properties_t *properties, obs_property_t *property, void *data)
{
	UNUSED_PARAMETER(properties);
	UNUSED_PARAMETER(property);
	IOSCamera *camera = (__bridge IOSCamera *)data;
	[camera restart];
	return false;
}

static obs_properties_t *camera_properties(void *data)
{
	obs_properties_t *properties = obs_properties_create();

	obs_property_t *devices = obs_properties_add_list(properties, "camera", obs_module_text("Camera.Device"),
							  OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
	obs_property_list_add_string(devices, "", "");

	for (AVCaptureDevice *device in camera_devices()) {
		const char *key = "Camera.External";

		if (device.position == AVCaptureDevicePositionBack)
			key = "Camera.Back";
		else if (device.position == AVCaptureDevicePositionFront)
			key = "Camera.Front";

		char label[256];
		snprintf(label, sizeof(label), obs_module_text(key), device.localizedName.UTF8String);
		obs_property_list_add_string(devices, label, device.uniqueID.UTF8String);
	}

	obs_property_t *resolutions = obs_properties_add_list(properties, "resolution",
							      obs_module_text("Camera.Resolution"),
							      OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_STRING);
	obs_property_list_add_string(resolutions, "640x480", "640x480");
	obs_property_list_add_string(resolutions, "1280x720", "1280x720");
	obs_property_list_add_string(resolutions, "1920x1080", "1920x1080");
	obs_property_list_add_string(resolutions, "3840x2160", "3840x2160");

	obs_property_t *rotation = obs_properties_add_list(properties, "rotation", obs_module_text("Camera.Rotation"),
							   OBS_COMBO_TYPE_LIST, OBS_COMBO_FORMAT_INT);
	obs_property_list_add_int(rotation, obs_module_text("Camera.Rotation.Landscape"), 0);
	obs_property_list_add_int(rotation, obs_module_text("Camera.Rotation.Portrait"), 90);
	obs_property_list_add_int(rotation, obs_module_text("Camera.Rotation.LandscapeFlipped"), 180);
	obs_property_list_add_int(rotation, obs_module_text("Camera.Rotation.PortraitFlipped"), 270);

	obs_properties_add_bool(properties, "mirror", obs_module_text("Camera.Mirror"));
	obs_properties_add_button2(properties, "restart", obs_module_text("Restart"), camera_restart, data);

	return properties;
}

struct obs_source_info ios_camera_info = {
	.id = "ios_camera",
	.type = OBS_SOURCE_TYPE_INPUT,
	.output_flags = OBS_SOURCE_ASYNC_VIDEO | OBS_SOURCE_DO_NOT_DUPLICATE,
	.get_name = camera_name,
	.create = camera_create,
	.destroy = camera_destroy,
	.update = camera_update,
	.get_defaults = camera_defaults,
	.get_properties = camera_properties,
	.icon_type = OBS_ICON_TYPE_CAMERA,
};
