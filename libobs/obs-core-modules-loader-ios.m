#import "obs-core-modules.h"

#import <obs-internal.h>
#import <obs.h>
#import <util/dstr.h>
#import <util/platform.h>

#import <Foundation/Foundation.h>

void load_core_modules(obs_find_module_callback2_t callback, void *data)
{
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *frameworks = [bundle privateFrameworksPath];
    NSString *resources = [bundle resourcePath];

    for (unsigned int i = 0; i < obs_core_modules_count; i++) {
        const char *name = obs_core_modules[i];
        NSString *moduleName = [NSString stringWithUTF8String:name];
        NSString *binPath = [NSString stringWithFormat:@"%@/lib%@.dylib", frameworks, moduleName];
        if ([moduleName isEqualToString:@"obs-websocket"]) {
            binPath = @"static:obs-websocket";
        }
        NSString *dataPath = [NSString stringWithFormat:@"%@/obs/obs-modules/core/%@", resources, moduleName];

        if (![binPath hasPrefix:@"static:"] && ![[NSFileManager defaultManager] fileExistsAtPath:binPath]) {
            blog(LOG_ERROR, "Core Module %s required but missing!", name);
            continue;
        }

        struct obs_module_info2 module_info = {
            .bin_path = [binPath UTF8String],
            .data_path = [dataPath UTF8String],
            .name = name,
            .type = OBS_MODULE_TYPE_CORE,
        };

        callback(data, &module_info);
    }
}
