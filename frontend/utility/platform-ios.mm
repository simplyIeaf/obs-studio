#include "platform.hpp"

#include <OBSApp.hpp>

#include <util/bmem.h>

#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>

#include <QLocale>
#include <QWidget>

#include <unistd.h>

using std::string;
using std::vector;

bool GetDataFilePath(const char *data, string &output)
{
    @autoreleasepool {
        NSString *resources = [[NSBundle mainBundle] resourcePath];
        if (!resources)
            return false;

        output = string([resources UTF8String]) + "/obs/obs-studio/" + data;
        return access(output.c_str(), R_OK) == 0;
    }
}

string GetDefaultVideoSavePath()
{
    @autoreleasepool {
        NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        if (dirs.count == 0)
            return string();

        NSString *recordings = [dirs.firstObject stringByAppendingPathComponent:@"Recordings"];
        [[NSFileManager defaultManager] createDirectoryAtPath:recordings
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        return string([recordings UTF8String]);
    }
}

vector<string> GetPreferredLocales()
{
    const string system = QLocale::system().name().replace('_', '-').toStdString();
    vector<string> matched;

    for (auto &locale_pair : GetLocaleNames()) {
        auto &locale = locale_pair.first;
        if (locale == system)
            return {locale};

        if (system.size() >= 2 && locale.substr(0, 2) == system.substr(0, 2))
            matched.push_back(locale);
    }

    return matched;
}

bool IsAlwaysOnTop(QWidget *window)
{
    return (window->windowFlags() & Qt::WindowStaysOnTopHint) != 0;
}

void SetAlwaysOnTop(QWidget *window, bool enable)
{
    Qt::WindowFlags flags = window->windowFlags();

    if (enable)
        flags |= Qt::WindowStaysOnTopHint;
    else
        flags &= ~Qt::WindowStaysOnTopHint;

    window->setWindowFlags(flags);
    window->show();
}

bool SetDisplayAffinitySupported(void)
{
    return false;
}

void TaskbarOverlayInit() {}
void TaskbarOverlaySetStatus(TaskbarOverlayStatus) {}

bool HighContrastEnabled()
{
    return UIAccessibilityDarkerSystemColorsEnabled();
}

void CheckIfAlreadyRunning(bool &already_running)
{
    already_running = false;
}

void EnableOSXVSync(bool) {}
void EnableOSXDockIcon(bool) {}

bool isInBundle()
{
    return true;
}

void InstallNSApplicationSubclass() {}
void InstallNSThreadLocks() {}
void disableColorSpaceConversion(QWidget *) {}
void SetMacOSDarkMode(bool) {}

#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#import <Network/Network.h>
#include <util/platform.h>
#include <QEventLoop>
#include <QTimer>

static void ObsStartNetworkMonitor(void) __attribute__((constructor));

static void ObsStartNetworkMonitor(void)
{
    static nw_path_monitor_t monitor;
    static bool first = true;
    static nw_path_status_t lastStatus = nw_path_status_invalid;
    static std::string lastWifi;
    static std::string lastCellular;

    monitor = nw_path_monitor_create();
    nw_path_monitor_set_queue(monitor, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    nw_path_monitor_set_update_handler(monitor, ^(nw_path_t path) {
        __block std::string wifi;
        __block std::string cellular;

        nw_path_enumerate_interfaces(path, ^bool(nw_interface_t interface) {
            const char *name = nw_interface_get_name(interface);
            nw_interface_type_t type = nw_interface_get_type(interface);
            if (name && type == nw_interface_type_wifi && wifi.empty())
                wifi = name;
            else if (name && type == nw_interface_type_cellular && cellular.empty())
                cellular = name;
            return true;
        });

        nw_path_status_t status = nw_path_get_status(path);
        os_network_set_interfaces(wifi.empty() ? nullptr : wifi.c_str(),
                                  cellular.empty() ? nullptr : cellular.c_str());

        bool changed = !first && (status != lastStatus || wifi != lastWifi || cellular != lastCellular);
        first = false;
        lastStatus = status;
        lastWifi = wifi;
        lastCellular = cellular;

        if (changed)
            os_network_change_notify();
    });
    nw_path_monitor_start(monitor);
}

void SetUploadNetworkPolicy(const char *mode)
{
    int policy = OS_NETWORK_WIFI;
    if (mode && strcmp(mode, "auto") == 0)
        policy = OS_NETWORK_AUTO;
    else if (mode && strcmp(mode, "cellular") == 0)
        policy = OS_NETWORK_CELLULAR;
    os_network_set_policy(policy);
    os_network_change_notify();
}

bool NetworkHasCellular()
{
    return os_network_has_cellular();
}

string GetIOSPluginDirectory()
{
    @autoreleasepool {
        NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        if (dirs.count == 0)
            return string();

        NSString *plugins = [dirs.firstObject stringByAppendingPathComponent:@"plugins"];
        [[NSFileManager defaultManager] createDirectoryAtPath:plugins
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        return string([plugins UTF8String]);
    }
}

static UIViewController *topViewController()
{
    UIWindow *window = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]])
            continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.isKeyWindow) {
                window = candidate;
                break;
            }
        }
        if (window)
            break;
    }

    if (!window) {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                window = ((UIWindowScene *)scene).windows.firstObject;
                if (window)
                    break;
            }
        }
    }

    UIViewController *controller = window.rootViewController;
    while (controller.presentedViewController)
        controller = controller.presentedViewController;
    return controller;
}

static NSString *mediaDirectory()
{
    NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *media = [dirs.firstObject stringByAppendingPathComponent:@"Media"];
    [[NSFileManager defaultManager] createDirectoryAtPath:media
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    return media;
}

@interface OBSMediaPickerDelegate : NSObject <PHPickerViewControllerDelegate>
@property(nonatomic, copy) void (^completion)(NSString *path);
@end

@implementation OBSMediaPickerDelegate

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results
{
    void (^completion)(NSString *) = self.completion;

    [picker dismissViewControllerAnimated:YES completion:nil];

    PHPickerResult *result = results.firstObject;
    if (!result) {
        completion(nil);
        return;
    }

    NSItemProvider *provider = result.itemProvider;
    NSString *stamp = [[NSUUID UUID].UUIDString substringToIndex:8];

    if ([provider hasItemConformingToTypeIdentifier:UTTypeMovie.identifier]) {
        [provider loadFileRepresentationForTypeIdentifier:UTTypeMovie.identifier
                                        completionHandler:^(NSURL *url, NSError *error) {
                                            if (!url || error) {
                                                dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
                                                return;
                                            }

                                            NSString *name = [NSString stringWithFormat:@"%@-%@", stamp,
                                                                                         url.lastPathComponent];
                                            NSString *target = [mediaDirectory() stringByAppendingPathComponent:name];
                                            [[NSFileManager defaultManager] removeItemAtPath:target error:nil];
                                            BOOL copied = [[NSFileManager defaultManager]
                                                copyItemAtURL:url
                                                        toURL:[NSURL fileURLWithPath:target]
                                                        error:nil];
                                            dispatch_async(dispatch_get_main_queue(),
                                                           ^{ completion(copied ? target : nil); });
                                        }];
        return;
    }

    if ([provider canLoadObjectOfClass:[UIImage class]]) {
        [provider loadObjectOfClass:[UIImage class]
                  completionHandler:^(id<NSItemProviderReading> object, NSError *error) {
                      UIImage *image = (UIImage *)object;
                      if (!image || error) {
                          dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
                          return;
                      }

                      NSString *target = [mediaDirectory()
                          stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.png", stamp]];
                      BOOL written = [UIImagePNGRepresentation(image) writeToFile:target atomically:YES];
                      dispatch_async(dispatch_get_main_queue(), ^{ completion(written ? target : nil); });
                  }];
        return;
    }

    completion(nil);
}

@end

string PickIOSMedia(bool images, bool videos)
{
    __block NSString *picked = nil;
    __block BOOL finished = NO;
    QEventLoop localLoop;
    QEventLoop *loop = &localLoop;

    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.selectionLimit = 1;

    NSMutableArray<PHPickerFilter *> *filters = [NSMutableArray array];
    if (images)
        [filters addObject:[PHPickerFilter imagesFilter]];
    if (videos)
        [filters addObject:[PHPickerFilter videosFilter]];
    if (filters.count)
        config.filter = [PHPickerFilter anyFilterMatchingSubfilters:filters];

    OBSMediaPickerDelegate *delegate = [[OBSMediaPickerDelegate alloc] init];
    delegate.completion = ^(NSString *path) {
        picked = path;
        finished = YES;
        loop->quit();
    };

    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = delegate;

    UIViewController *presenter = topViewController();
    if (!presenter)
        return string();

    [presenter presentViewController:picker animated:YES completion:nil];

    if (!finished)
        localLoop.exec();

    return picked ? string([picked UTF8String]) : string();
}

static UIWindow *splashWindow = nil;

static UIWindowScene *firstWindowScene()
{
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]])
            return (UIWindowScene *)scene;
    }
    return nil;
}

void IOSShowSplash()
{
    @autoreleasepool {
        if (splashWindow) {
            if (!splashWindow.windowScene) {
                UIWindowScene *late = firstWindowScene();
                if (late)
                    splashWindow.windowScene = late;
            }
            splashWindow.hidden = NO;
            [splashWindow layoutIfNeeded];
            [CATransaction flush];
            return;
        }

        UIWindowScene *windowScene = firstWindowScene();

        UIWindow *window = windowScene ? [[UIWindow alloc] initWithWindowScene:windowScene]
                                       : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
        window.windowLevel = UIWindowLevelAlert + 1000;
        UIColor *background = [UIColor colorWithRed:0x17 / 255.0 green:0x17 / 255.0 blue:0x1A / 255.0 alpha:1.0];
        window.backgroundColor = background;

        UIViewController *controller = [[UIViewController alloc] init];
        controller.view.backgroundColor = background;

        UIImageView *logo = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"SplashLogo"]];
        logo.translatesAutoresizingMaskIntoConstraints = NO;
        logo.contentMode = UIViewContentModeScaleAspectFit;

        UILabel *title = [[UILabel alloc] init];
        title.text = @"OBS Studio";
        title.textColor = UIColor.whiteColor;
        title.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
        title.textAlignment = NSTextAlignmentCenter;

        UILabel *status = [[UILabel alloc] init];
        status.text = @"Loading";
        status.textColor = [UIColor colorWithRed:0xB0 / 255.0 green:0xB0 / 255.0 blue:0xB8 / 255.0 alpha:1.0];
        status.font = [UIFont systemFontOfSize:14];
        status.textAlignment = NSTextAlignmentCenter;

        UIStackView *column = [[UIStackView alloc] initWithArrangedSubviews:@[ logo, title, status ]];
        column.translatesAutoresizingMaskIntoConstraints = NO;
        column.axis = UILayoutConstraintAxisVertical;
        column.alignment = UIStackViewAlignmentCenter;
        [column setCustomSpacing:16 afterView:logo];
        [column setCustomSpacing:6 afterView:title];
        [controller.view addSubview:column];

        [NSLayoutConstraint activateConstraints:@[
            [logo.widthAnchor constraintEqualToConstant:96],
            [logo.heightAnchor constraintEqualToConstant:96],
            [column.centerXAnchor constraintEqualToAnchor:controller.view.centerXAnchor],
            [column.centerYAnchor constraintEqualToAnchor:controller.view.centerYAnchor],
        ]];

        window.rootViewController = controller;
        window.hidden = NO;
        splashWindow = window;
        [window layoutIfNeeded];
        [CATransaction flush];
    }
}

void IOSHideSplash()
{
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIApplication sharedApplication].idleTimerDisabled = YES;
        UIWindow *window = splashWindow;
        if (!window)
            return;

        splashWindow = nil;
        [UIView animateWithDuration:0.25
            animations:^{ window.alpha = 0.0; }
            completion:^(BOOL) {
                window.hidden = YES;
            }];
    });
}

double GetIOSUIScale()
{
	CGRect bounds = [UIScreen mainScreen].bounds;
	double width = MAX(bounds.size.width, bounds.size.height);
	double height = MIN(bounds.size.width, bounds.size.height);
	double scale = MIN(width / 1100.0, height / 620.0);
	return MIN(1.0, MAX(0.5, scale));
}
