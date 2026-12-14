#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <util/bmem.h>
#include <util/platform.h>

#include "ios-capture.h"

#define DEFAULT_URL "https://obsproject.com/browser-source"
#define DEFAULT_CSS "body { background-color: rgba(0, 0, 0, 0); margin: 0px auto; overflow: hidden; }"

@interface IOSBrowser : NSObject
@property(nonatomic, assign) obs_source_t *source;
@property(nonatomic, strong) WKWebView *webView;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, copy) NSString *url;
@property(nonatomic, copy) NSString *css;
@property(nonatomic, assign) int width;
@property(nonatomic, assign) int height;
@property(nonatomic, assign) int fps;
@property(nonatomic, assign) BOOL shutdownWhenHidden;
@property(nonatomic, assign) BOOL visible;
@property(nonatomic, assign) BOOL dead;
@property(nonatomic, assign) BOOL snapshotPending;
- (instancetype)initWithSource:(obs_source_t *)source;
- (void)applyURL:(NSString *)url
	     css:(NSString *)css
	   width:(int)width
	  height:(int)height
	     fps:(int)fps
	shutdown:(BOOL)shutdown;
- (void)refresh;
- (void)setVisible:(BOOL)visible;
- (void)destroy;
@end

static pthread_mutex_t browser_mutex = PTHREAD_MUTEX_INITIALIZER;

static void run_on_main(void (^block)(void))
{
	if ([NSThread isMainThread])
		block();
	else
		dispatch_async(dispatch_get_main_queue(), block);
}

static UIView *host_view(void)
{
	for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
		if (![scene isKindOfClass:[UIWindowScene class]])
			continue;
		for (UIWindow *window in ((UIWindowScene *)scene).windows) {
			if (window.isKeyWindow)
				return window;
		}
	}

	for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
		if ([scene isKindOfClass:[UIWindowScene class]]) {
			UIWindow *first = ((UIWindowScene *)scene).windows.firstObject;
			if (first)
				return first;
		}
	}
	return nil;
}

@implementation IOSBrowser

- (instancetype)initWithSource:(obs_source_t *)source
{
	self = [super init];
	if (self) {
		_source = source;
		_visible = YES;
	}
	return self;
}

- (void)applyURL:(NSString *)url
	     css:(NSString *)css
	   width:(int)width
	  height:(int)height
	     fps:(int)fps
	shutdown:(BOOL)shutdown
{
	run_on_main(^{
		if (self.dead)
			return;

		BOOL rebuild = !self.webView || ![self.css isEqualToString:css] || self.width != width ||
			       self.height != height;
		BOOL reload = rebuild || ![self.url isEqualToString:url];

		self.url = url;
		self.css = css;
		self.width = width;
		self.height = height;
		self.fps = fps;
		self.shutdownWhenHidden = shutdown;

		if (rebuild)
			[self buildWebView];
		if (reload)
			[self load];

		[self updateRunning];
	});
}

- (void)buildWebView
{
	[self.webView removeFromSuperview];

	WKWebViewConfiguration *config = [[WKWebViewConfiguration alloc] init];
	config.allowsInlineMediaPlayback = YES;
	config.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;

	if (self.css.length) {
		NSData *data = [NSJSONSerialization dataWithJSONObject:@[self.css] options:0 error:nil];
		NSString *json = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"[\"\"]";
		NSString *script =
			[NSString stringWithFormat:@"(function(){var s=document.createElement('style');"
						    "s.textContent=%@[0];"
						    "(document.head||document.documentElement).appendChild(s);})();",
						   json];
		WKUserScript *user_script = [[WKUserScript alloc] initWithSource:script
								   injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
								forMainFrameOnly:YES];
		[config.userContentController addUserScript:user_script];
	}

	CGRect frame = CGRectMake(0, 0, self.width, self.height);
	WKWebView *view = [[WKWebView alloc] initWithFrame:frame configuration:config];
	view.opaque = NO;
	view.backgroundColor = UIColor.clearColor;
	view.scrollView.backgroundColor = UIColor.clearColor;
	view.scrollView.scrollEnabled = NO;
	view.userInteractionEnabled = NO;
	view.alpha = 0.01;
	view.layer.zPosition = -1000;

	self.webView = view;
	[self attach];
}

- (void)attach
{
	if (!self.webView || self.webView.superview)
		return;

	UIView *host = host_view();
	if (!host)
		return;

	self.webView.frame = CGRectMake(0, 0, self.width, self.height);
	[host insertSubview:self.webView atIndex:0];
}

- (void)load
{
	if (!self.webView)
		return;

	NSURL *url = [NSURL URLWithString:self.url];
	if (!url || self.url.length == 0) {
		[self.webView loadHTMLString:@"" baseURL:nil];
		return;
	}

	if (url.isFileURL) {
		[self.webView loadFileURL:url allowingReadAccessToURL:[url URLByDeletingLastPathComponent]];
	} else {
		[self.webView loadRequest:[NSURLRequest requestWithURL:url]];
	}
}

- (void)refresh
{
	run_on_main(^{
		if (self.dead || !self.webView)
			return;
		[self.webView reloadFromOrigin];
	});
}

- (void)setVisible:(BOOL)visible
{
	run_on_main(^{
		if (self.dead)
			return;
		_visible = visible;
		[self updateRunning];
	});
}

- (void)updateRunning
{
	BOOL run = self.webView && (self.visible || !self.shutdownWhenHidden);

	if (!run) {
		[self.timer invalidate];
		self.timer = nil;
		return;
	}

	[self.timer invalidate];
	NSTimeInterval interval = 1.0 / (self.fps < 1 ? 30 : self.fps);
	self.timer = [NSTimer scheduledTimerWithTimeInterval:interval
						      target:self
						    selector:@selector(snapshot)
						    userInfo:nil
						     repeats:YES];
	[[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
}

- (void)snapshot
{
	if (self.dead || self.snapshotPending || !self.webView)
		return;

	[self attach];

	self.snapshotPending = YES;

	int width = self.width;
	int height = self.height;

	WKSnapshotConfiguration *config = [[WKSnapshotConfiguration alloc] init];
	config.rect = CGRectMake(0, 0, width, height);
	config.snapshotWidth = @(width);
	config.afterScreenUpdates = NO;

	[self.webView takeSnapshotWithConfiguration:config
				  completionHandler:^(UIImage *image, NSError *error) {
					  self.snapshotPending = NO;
					  if (!image || error)
						  return;
					  [self deliver:image width:width height:height];
				  }];
}

- (void)deliver:(UIImage *)image width:(int)width height:(int)height
{
	CGImageRef cg = image.CGImage;
	if (!cg)
		return;

	size_t size = (size_t)width * height * 4;
	uint8_t *pixels = bzalloc(size);
	CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
	CGContextRef ctx = CGBitmapContextCreate(pixels, width, height, 8, (size_t)width * 4, space,
						 kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
	CGColorSpaceRelease(space);

	if (!ctx) {
		bfree(pixels);
		return;
	}

	CGContextDrawImage(ctx, CGRectMake(0, 0, width, height), cg);
	CGContextRelease(ctx);

	for (size_t i = 0; i < size; i += 4) {
		uint32_t alpha = pixels[i + 3];

		if (alpha == 255 || alpha == 0) {
			if (alpha == 0)
				pixels[i] = pixels[i + 1] = pixels[i + 2] = 0;
			continue;
		}

		for (size_t c = 0; c < 3; c++) {
			uint32_t value = (pixels[i + c] * 255 + alpha / 2) / alpha;
			pixels[i + c] = value > 255 ? 255 : (uint8_t)value;
		}
	}

	pthread_mutex_lock(&browser_mutex);
	if (!self.dead) {
		struct obs_source_frame frame = {0};
		frame.data[0] = pixels;
		frame.linesize[0] = (uint32_t)width * 4;
		frame.width = (uint32_t)width;
		frame.height = (uint32_t)height;
		frame.format = VIDEO_FORMAT_RGBA;
		frame.timestamp = os_gettime_ns();
		frame.full_range = true;
		obs_source_output_video(self.source, &frame);
	}
	pthread_mutex_unlock(&browser_mutex);

	bfree(pixels);
}

- (void)destroy
{
	pthread_mutex_lock(&browser_mutex);
	self.dead = YES;
	pthread_mutex_unlock(&browser_mutex);

	run_on_main(^{
		[self.timer invalidate];
		self.timer = nil;
		[self.webView stopLoading];
		[self.webView removeFromSuperview];
		self.webView = nil;
	});
}

@end

static const char *browser_name(void *unused)
{
	UNUSED_PARAMETER(unused);
	return obs_module_text("BrowserSource");
}

static int browser_fps(obs_data_t *settings)
{
	if (obs_data_get_bool(settings, "fps_custom")) {
		int fps = (int)obs_data_get_int(settings, "fps");
		return fps < 1 ? 1 : (fps > 60 ? 60 : fps);
	}

	struct obs_video_info ovi;
	if (obs_get_video_info(&ovi) && ovi.fps_den) {
		int fps = (int)((ovi.fps_num + ovi.fps_den / 2) / ovi.fps_den);
		return fps < 1 ? 1 : (fps > 60 ? 60 : fps);
	}

	return 30;
}

static void browser_apply(IOSBrowser *browser, obs_data_t *settings)
{
	NSString *url;
	if (obs_data_get_bool(settings, "is_local_file")) {
		const char *path = obs_data_get_string(settings, "local_file");
		url = [NSString stringWithFormat:@"file://%s", path ? path : ""];
	} else {
		const char *value = obs_data_get_string(settings, "url");
		url = [NSString stringWithUTF8String:value ? value : ""];
	}

	int width = (int)obs_data_get_int(settings, "width");
	int height = (int)obs_data_get_int(settings, "height");
	if (width < 1)
		width = 800;
	if (height < 1)
		height = 600;
	if (width > 4096)
		width = 4096;
	if (height > 4096)
		height = 4096;

	const char *css = obs_data_get_string(settings, "css");

	[browser applyURL:url
		      css:[NSString stringWithUTF8String:css ? css : ""]
		    width:width
		   height:height
		      fps:browser_fps(settings)
		 shutdown:obs_data_get_bool(settings, "shutdown")];
}

static void *browser_create(obs_data_t *settings, obs_source_t *source)
{
	IOSBrowser *browser = [[IOSBrowser alloc] initWithSource:source];
	void *data = (void *)CFBridgingRetain(browser);
	browser_apply(browser, settings);
	return data;
}

static void browser_update(void *data, obs_data_t *settings)
{
	browser_apply((__bridge IOSBrowser *)data, settings);
}

static void browser_destroy(void *data)
{
	IOSBrowser *browser = CFBridgingRelease(data);
	[browser destroy];
}

static void browser_show(void *data)
{
	[(__bridge IOSBrowser *)data setVisible:YES];
}

static void browser_hide(void *data)
{
	[(__bridge IOSBrowser *)data setVisible:NO];
}

static void browser_activate(void *data)
{
	IOSBrowser *browser = (__bridge IOSBrowser *)data;
	obs_data_t *settings = obs_source_get_settings(browser.source);

	if (obs_data_get_bool(settings, "restart_when_active"))
		[browser refresh];

	obs_data_release(settings);
}

static void browser_defaults(obs_data_t *settings)
{
	obs_data_set_default_string(settings, "url", DEFAULT_URL);
	obs_data_set_default_int(settings, "width", 800);
	obs_data_set_default_int(settings, "height", 600);
	obs_data_set_default_bool(settings, "fps_custom", false);
	obs_data_set_default_int(settings, "fps", 30);
	obs_data_set_default_bool(settings, "shutdown", false);
	obs_data_set_default_bool(settings, "restart_when_active", false);
	obs_data_set_default_string(settings, "css", DEFAULT_CSS);
}

static bool local_file_changed(obs_properties_t *properties, obs_property_t *property, obs_data_t *settings)
{
	UNUSED_PARAMETER(property);
	bool local = obs_data_get_bool(settings, "is_local_file");

	obs_property_set_visible(obs_properties_get(properties, "url"), !local);
	obs_property_set_visible(obs_properties_get(properties, "local_file"), local);
	return true;
}

static bool refresh_clicked(obs_properties_t *properties, obs_property_t *property, void *data)
{
	UNUSED_PARAMETER(properties);
	UNUSED_PARAMETER(property);
	[(__bridge IOSBrowser *)data refresh];
	return false;
}

static obs_properties_t *browser_properties(void *data)
{
	obs_properties_t *properties = obs_properties_create();

	obs_property_t *local = obs_properties_add_bool(properties, "is_local_file", obs_module_text("LocalFile"));
	obs_property_set_modified_callback(local, local_file_changed);

	obs_properties_add_text(properties, "url", "URL", OBS_TEXT_DEFAULT);
	obs_properties_add_path(properties, "local_file", obs_module_text("LocalFile"), OBS_PATH_FILE, "*.*", NULL);

	obs_properties_add_int(properties, "width", obs_module_text("Width"), 1, 4096, 1);
	obs_properties_add_int(properties, "height", obs_module_text("Height"), 1, 4096, 1);
	obs_properties_add_bool(properties, "fps_custom", obs_module_text("CustomFrameRate"));
	obs_properties_add_int(properties, "fps", "FPS", 1, 60, 1);
	obs_properties_add_text(properties, "css", obs_module_text("CustomCSS"), OBS_TEXT_MULTILINE);
	obs_properties_add_bool(properties, "shutdown", obs_module_text("ShutdownHidden"));
	obs_properties_add_bool(properties, "restart_when_active", obs_module_text("RestartWhenActive"));
	obs_properties_add_button2(properties, "refresh", obs_module_text("RefreshPage"), refresh_clicked, data);

	if (data) {
		IOSBrowser *browser = (__bridge IOSBrowser *)data;
		obs_data_t *settings = obs_source_get_settings(browser.source);
		bool is_local = obs_data_get_bool(settings, "is_local_file");
		obs_property_set_visible(obs_properties_get(properties, "url"), !is_local);
		obs_property_set_visible(obs_properties_get(properties, "local_file"), is_local);
		obs_data_release(settings);
	} else {
		obs_property_set_visible(obs_properties_get(properties, "local_file"), false);
	}

	return properties;
}

struct obs_source_info ios_browser_info = {
	.id = "browser_source",
	.type = OBS_SOURCE_TYPE_INPUT,
	.output_flags = OBS_SOURCE_ASYNC_VIDEO | OBS_SOURCE_DO_NOT_DUPLICATE,
	.get_name = browser_name,
	.create = browser_create,
	.destroy = browser_destroy,
	.update = browser_update,
	.show = browser_show,
	.hide = browser_hide,
	.activate = browser_activate,
	.get_defaults = browser_defaults,
	.get_properties = browser_properties,
	.icon_type = OBS_ICON_TYPE_BROWSER,
};
