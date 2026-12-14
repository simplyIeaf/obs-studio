#include "IOSBackground.hpp"

#import <BackgroundTasks/BackgroundTasks.h>
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

#include <mutex>

#include <obs.h>

#define OBS_BG_BASE_IDENTIFIER @"com.obsproject.studio.background"
#define OBS_BG_WILDCARD_IDENTIFIER @"com.obsproject.studio.background.*"

#if defined(__IPHONE_26_0) && __IPHONE_OS_VERSION_MAX_ALLOWED >= 260000
#define OBS_HAS_CONTINUED_PROCESSING 1
#endif

namespace {
std::mutex stateMutex;
std::function<void()> expirationHandler;
bool wanted = false;
bool submitted = false;
NSDate *startedAt = nil;
dispatch_source_t progressTimer = nil;
id activeTask = nil;
} // namespace

#ifdef OBS_HAS_CONTINUED_PROCESSING

static void finishTask(BOOL success)
{
    id task = nil;
    dispatch_source_t timer = nil;

    {
        std::lock_guard<std::mutex> lock(stateMutex);
        task = activeTask;
        activeTask = nil;
        timer = progressTimer;
        progressTimer = nil;
        submitted = false;
    }

    if (timer)
        dispatch_source_cancel(timer);

    if (task)
        [(BGContinuedProcessingTask *)task setTaskCompleted:success];
}

static void startProgress(BGContinuedProcessingTask *task)
{
    task.progress.totalUnitCount = 1000;
    task.progress.completedUnitCount = 1;

    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), 5 * NSEC_PER_SEC,
                              NSEC_PER_SEC);

    dispatch_source_set_event_handler(timer, ^{
        NSDate *start = nil;
        {
            std::lock_guard<std::mutex> lock(stateMutex);
            start = startedAt;
        }
        if (!start)
            return;

        NSTimeInterval elapsed = -[start timeIntervalSinceNow];
        double fraction = 1.0 - exp(-elapsed / 3600.0);
        task.progress.completedUnitCount = (int64_t)(fraction * 990.0) + 1;

        int minutes = (int)(elapsed / 60.0);
        [task updateTitle:@"OBS Studio is live"
                 subtitle:[NSString stringWithFormat:@"Running for %d min", minutes]];
    });

    {
        std::lock_guard<std::mutex> lock(stateMutex);
        progressTimer = timer;
    }

    dispatch_resume(timer);
}

@interface OBSBackgroundRegistrar : NSObject
@end

@implementation OBSBackgroundRegistrar

+ (void)load
{
    [[BGTaskScheduler sharedScheduler]
        registerForTaskWithIdentifier:OBS_BG_WILDCARD_IDENTIFIER
                           usingQueue:nil
                        launchHandler:^(__kindof BGTask *task) {
                            BGContinuedProcessingTask *continued = (BGContinuedProcessingTask *)task;

                            bool keep;
                            {
                                std::lock_guard<std::mutex> lock(stateMutex);
                                keep = wanted;
                                if (keep)
                                    activeTask = continued;
                            }

                            if (!keep) {
                                [continued setTaskCompleted:YES];
                                return;
                            }

                            continued.expirationHandler = ^{
                                blog(LOG_WARNING, "[ios-background] the system ended the background task");

                                std::function<void()> handler;
                                {
                                    std::lock_guard<std::mutex> lock(stateMutex);
                                    handler = expirationHandler;
                                }
                                if (handler)
                                    handler();

                                finishTask(NO);
                            };

                            dispatch_async(dispatch_get_main_queue(), ^{
                                startProgress(continued);
                            });
                        }];
}

@end

bool IOSBackground::GPUSupported()
{
    if (@available(iOS 26.0, *))
        return ([BGTaskScheduler sharedScheduler].supportedResources & BGContinuedProcessingTaskRequestResourcesGPU) != 0;
    return false;
}

static void BeginTask()
{
    if (@available(iOS 26.0, *)) {
        {
            std::lock_guard<std::mutex> lock(stateMutex);
            if (wanted)
                return;
            wanted = true;
            startedAt = [NSDate date];
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *identifier =
                [NSString stringWithFormat:@"%@.%@", OBS_BG_BASE_IDENTIFIER, [[NSUUID UUID] UUIDString]];
            BGContinuedProcessingTaskRequest *request =
                [[BGContinuedProcessingTaskRequest alloc] initWithIdentifier:identifier
                                                                       title:@"OBS Studio is live"
                                                                    subtitle:@"Streaming or recording"];
            request.strategy = BGContinuedProcessingTaskRequestSubmissionStrategyQueue;

            if (IOSBackground::GPUSupported()) {
                request.requiredResources = BGContinuedProcessingTaskRequestResourcesGPU;
                blog(LOG_INFO, "[ios-background] requesting background GPU access");
            } else {
                blog(LOG_WARNING, "[ios-background] background GPU access is not supported on this device, "
                                  "rendering will pause when OBS is not on screen");
            }

            NSError *error = nil;
            if (![[BGTaskScheduler sharedScheduler] submitTaskRequest:request error:&error]) {
                blog(LOG_WARNING, "[ios-background] could not submit the background task: %s",
                     error.localizedDescription.UTF8String);
                return;
            }

            std::lock_guard<std::mutex> lock(stateMutex);
            submitted = true;
        });
    }
}

static void EndTask()
{
    {
        std::lock_guard<std::mutex> lock(stateMutex);
        if (!wanted)
            return;
        wanted = false;
        startedAt = nil;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        finishTask(YES);
    });
}

#else

bool IOSBackground::GPUSupported()
{
    return false;
}

static void BeginTask()
{
    {
        std::lock_guard<std::mutex> lock(stateMutex);
        wanted = true;
    }
    blog(LOG_WARNING, "[ios-background] this build has no iOS 26 SDK support");
}

static void EndTask()
{
    std::lock_guard<std::mutex> lock(stateMutex);
    wanted = false;
}

#endif

void IOSBackground::SetExpirationHandler(std::function<void()> handler)
{
    std::lock_guard<std::mutex> lock(stateMutex);
    expirationHandler = std::move(handler);
}

static AVAudioEngine *keepAliveEngine = nil;
static AVAudioPlayerNode *keepAlivePlayer = nil;
static id backgroundObserver = nil;
static id foregroundObserver = nil;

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

static void installObservers()
{
    if (backgroundObserver)
        return;

    backgroundObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationWillResignActiveNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *) {
                    bool active;
                    bool gpu;
                    {
                        std::lock_guard<std::mutex> lock(stateMutex);
                        active = wanted;
                        gpu = activeTask != nil;
                    }

                    if (!active)
                        return;

                    if (gpu && IOSBackground::GPUSupported()) {
                        blog(LOG_INFO, "[ios-background] continuing with background GPU access");
                        return;
                    }

                    blog(LOG_INFO, "[ios-background] no GPU in the background, switching to the CPU compositor");
                    obs_set_external_video_mode(true);
                }];

    foregroundObserver = [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationDidBecomeActiveNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *) {
                    obs_set_external_video_mode(false);
                }];
}

void IOSBackground::Begin()
{
    dispatch_async(dispatch_get_main_queue(), ^{
        installObservers();
        startKeepAlive();
    });
    BeginTask();
}

void IOSBackground::End()
{
    EndTask();
    dispatch_async(dispatch_get_main_queue(), ^{
        obs_set_external_video_mode(false);
        stopKeepAlive();
    });
}
