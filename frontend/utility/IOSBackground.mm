#include "IOSBackground.hpp"

#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#include <mutex>

#include <obs.h>

namespace {
std::mutex stateMutex;
std::function<void()> expirationHandler;
bool live = false;
bool remoteControl = false;
AVAudioEngine *keepAliveEngine = nil;
AVAudioPlayerNode *keepAlivePlayer = nil;
id resignObserver = nil;
id activeObserver = nil;
dispatch_source_t watchdog = nil;
int idleTicks = 0;
} // namespace

bool IOSBackground::GPUSupported()
{
    return false;
}

void IOSBackground::SetExpirationHandler(std::function<void()> handler)
{
    std::lock_guard<std::mutex> lock(stateMutex);
    expirationHandler = std::move(handler);
}

static bool isLive()
{
    std::lock_guard<std::mutex> lock(stateMutex);
    return live;
}

static bool isRemoteControl()
{
    std::lock_guard<std::mutex> lock(stateMutex);
    return remoteControl;
}

static bool isBackgroundWorkNeeded()
{
    std::lock_guard<std::mutex> lock(stateMutex);
    return live || remoteControl;
}

static void startKeepAlive()
{
    if (keepAliveEngine)
        return;

    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *error = nil;
    [session setCategory:AVAudioSessionCategoryPlayAndRecord
                    mode:AVAudioSessionModeDefault
                 options:AVAudioSessionCategoryOptionMixWithOthers | AVAudioSessionCategoryOptionDefaultToSpeaker |
                         AVAudioSessionCategoryOptionAllowBluetooth
                   error:&error];
    [session setActive:YES error:&error];

    AVAudioEngine *engine = [[AVAudioEngine alloc] init];
    AVAudioPlayerNode *player = [[AVAudioPlayerNode alloc] init];
    AVAudioFormat *format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100 channels:2];
    AVAudioPCMBuffer *buffer = [[AVAudioPCMBuffer alloc] initWithPCMFormat:format frameCapacity:4410];
    buffer.frameLength = 4410;
    for (AVAudioChannelCount c = 0; c < format.channelCount; c++)
        memset(buffer.floatChannelData[c], 0, sizeof(float) * buffer.frameLength);

    [engine attachNode:player];
    [engine connect:player to:engine.mainMixerNode format:format];
    [player scheduleBuffer:buffer atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];

    if (![engine startAndReturnError:&error]) {
        blog(LOG_WARNING, "[ios-background] keep-alive audio failed: %s", error.localizedDescription.UTF8String);
        return;
    }

    [player play];
    keepAliveEngine = engine;
    keepAlivePlayer = player;
}

static void stopKeepAlive()
{
    [keepAlivePlayer stop];
    [keepAliveEngine stop];
    keepAlivePlayer = nil;
    keepAliveEngine = nil;
}

static void stopWatchdog()
{
    if (!watchdog)
        return;

    dispatch_source_cancel(watchdog);
    watchdog = nil;
    idleTicks = 0;
}

static void finishBackground()
{
    {
        std::lock_guard<std::mutex> lock(stateMutex);
        live = false;
    }

    stopWatchdog();

    if (isRemoteControl()) {
        if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive)
            obs_set_external_video_mode(false);
        return;
    }

    obs_set_external_video_mode(false);
    stopKeepAlive();
}

static void startWatchdog()
{
    if (watchdog)
        return;

    idleTicks = 0;
    watchdog = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(watchdog, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC,
                              NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(watchdog, ^{
        video_t *video = obs_get_video();
        if (video && video_output_active(video)) {
            idleTicks = 0;
            return;
        }

        if (++idleTicks >= 4) {
            blog(LOG_INFO, "[ios-background] no active outputs, releasing background resources");
            finishBackground();
        }
    });
    dispatch_resume(watchdog);
}

static void enterCompositor(const char *reason)
{
    if (!isBackgroundWorkNeeded() || obs_get_external_video_mode() || obs_external_video_pending())
        return;

    blog(LOG_INFO, "[ios-background] %s, switching to the CPU compositor", reason);
    obs_set_external_video_mode(true);
}

static void leaveCompositor()
{
    if (!obs_get_external_video_mode() && !obs_external_video_pending())
        return;

    blog(LOG_INFO, "[ios-background] back on screen, switching to the GPU renderer");
    obs_set_external_video_mode(false);
}

static void installObservers()
{
    if (resignObserver)
        return;

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];

    resignObserver = [center addObserverForName:UIApplicationWillResignActiveNotification
                                         object:nil
                                          queue:[NSOperationQueue mainQueue]
                                     usingBlock:^(NSNotification *) {
                                         enterCompositor("app is no longer active");
                                     }];

    activeObserver = [center addObserverForName:UIApplicationDidBecomeActiveNotification
                                         object:nil
                                          queue:[NSOperationQueue mainQueue]
                                     usingBlock:^(NSNotification *) {
                                         leaveCompositor();
                                     }];
}

void IOSBackground::Begin()
{
    {
        std::lock_guard<std::mutex> lock(stateMutex);
        live = true;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        installObservers();
        startKeepAlive();
        startWatchdog();

        if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive)
            enterCompositor("app is already in the background");
    });
}

void IOSBackground::End()
{
    {
        std::lock_guard<std::mutex> lock(stateMutex);
        live = false;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        finishBackground();
    });
}

void IOSBackground::SetRemoteControl(bool active)
{
    {
        std::lock_guard<std::mutex> lock(stateMutex);
        remoteControl = active;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        if (active) {
            installObservers();
            startKeepAlive();
            if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive)
                enterCompositor("the app is in the background with remote control enabled");
            return;
        }

        if (!isLive()) {
            if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive)
                obs_set_external_video_mode(false);
            stopKeepAlive();
        }
    });
}

extern "C" void obs_ios_remote_control_active(bool active)
{
    IOSBackground::SetRemoteControl(active);
}
