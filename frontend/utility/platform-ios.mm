#include "platform.hpp"

#include <OBSApp.hpp>

#include <util/bmem.h>

#import <Foundation/Foundation.h>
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

#include <QEventLoop>
#include <QTimer>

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

void IOSShowSplash()
{
    @autoreleasepool {
        if (splashWindow)
            return;

        UIWindowScene *windowScene = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if ([scene isKindOfClass:[UIWindowScene class]]) {
                windowScene = (UIWindowScene *)scene;
                break;
            }
        }

        UIWindow *window = windowScene ? [[UIWindow alloc] initWithWindowScene:windowScene]
                                       : [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
        window.windowLevel = UIWindowLevelAlert + 1000;
        window.backgroundColor = [UIColor colorWithRed:0.09 green:0.09 blue:0.10 alpha:1.0];

        UIViewController *controller = [[UIViewController alloc] init];
        controller.view.backgroundColor = window.backgroundColor;

        UIImageView *logo = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"AppIcon60x60"]];
        logo.translatesAutoresizingMaskIntoConstraints = NO;
        logo.contentMode = UIViewContentModeScaleAspectFit;
        logo.layer.cornerRadius = 26;
        logo.layer.masksToBounds = YES;

        UIActivityIndicatorView *spinner =
            [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
        spinner.translatesAutoresizingMaskIntoConstraints = NO;
        spinner.color = UIColor.whiteColor;
        [spinner startAnimating];

        UILabel *label = [[UILabel alloc] init];
        label.translatesAutoresizingMaskIntoConstraints = NO;
        label.text = @"Loading OBS Studio";
        label.textColor = UIColor.whiteColor;
        label.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];

        [controller.view addSubview:logo];
        [controller.view addSubview:label];
        [controller.view addSubview:spinner];

        [NSLayoutConstraint activateConstraints:@[
            [logo.centerXAnchor constraintEqualToAnchor:controller.view.centerXAnchor],
            [logo.centerYAnchor constraintEqualToAnchor:controller.view.centerYAnchor constant:-50],
            [logo.widthAnchor constraintEqualToConstant:120],
            [logo.heightAnchor constraintEqualToConstant:120],
            [label.centerXAnchor constraintEqualToAnchor:controller.view.centerXAnchor],
            [label.topAnchor constraintEqualToAnchor:logo.bottomAnchor constant:24],
            [spinner.centerXAnchor constraintEqualToAnchor:controller.view.centerXAnchor],
            [spinner.topAnchor constraintEqualToAnchor:label.bottomAnchor constant:16],
        ]];

        window.rootViewController = controller;
        window.hidden = NO;
        splashWindow = window;
    }
}

void IOSHideSplash()
{
    dispatch_async(dispatch_get_main_queue(), ^{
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
