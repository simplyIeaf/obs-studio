#include "util/dstr.h"
#include "util/platform.h"
#include "obs.h"
#include "obs-internal.h"

#include <sys/sysctl.h>
#include <sys/utsname.h>

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

const char *get_module_extension(void)
{
    return ".dylib";
}

char *find_libobs_data_file(const char *file)
{
    NSString *base = [[NSBundle mainBundle] resourcePath];
    NSString *path = [base stringByAppendingFormat:@"/obs/libobs/%s", file];

    if (![[NSFileManager defaultManager] fileExistsAtPath:path])
        return NULL;

    return bstrdup(path.UTF8String);
}

static void log_sysctl_string(const char *label, const char *name)
{
    size_t size = 0;

    if (sysctlbyname(name, NULL, &size, NULL, 0) != 0 || size == 0)
        return;

    char *value = bmalloc(size);
    if (sysctlbyname(name, value, &size, NULL, 0) == 0)
        blog(LOG_INFO, "%s: %s", label, value);
    bfree(value);
}

void log_system_info(void)
{
    struct utsname name;

    if (uname(&name) == 0)
        blog(LOG_INFO, "Model Identifier: %s", name.machine);

    log_sysctl_string("Hardware Model", "hw.model");

    blog(LOG_INFO, "Physical Cores: %d, Logical Cores: %d", os_get_physical_cores(), os_get_logical_cores());
    blog(LOG_INFO, "Physical Memory: %lluMB Total", (unsigned long long) (os_get_sys_total_size() / 1024 / 1024));

    NSProcessInfo *info = [NSProcessInfo processInfo];
    blog(LOG_INFO, "OS Name: iPadOS/iOS");
    blog(LOG_INFO, "OS Version: %s", [[info operatingSystemVersionString] UTF8String]);

    log_sysctl_string("Kernel Version", "kern.osrelease");
}

void *obs_graphics_thread_autorelease(void *param)
{
    @autoreleasepool {
        return obs_graphics_thread(param);
    }
}

bool obs_graphics_thread_loop_autorelease(struct obs_graphics_context *context)
{
    @autoreleasepool {
        return obs_graphics_thread_loop(context);
    }
}

struct ios_key {
    obs_key_t key;
    int code;
    const char *name;
};

static const struct ios_key ios_keys[] = {
    {OBS_KEY_RETURN, 0x28, "Return"},
    {OBS_KEY_ESCAPE, 0x29, "Escape"},
    {OBS_KEY_BACKSPACE, 0x2A, "Backspace"},
    {OBS_KEY_TAB, 0x2B, "Tab"},
    {OBS_KEY_SPACE, 0x2C, "Space"},
    {OBS_KEY_MINUS, 0x2D, "-"},
    {OBS_KEY_EQUAL, 0x2E, "="},
    {OBS_KEY_BRACKETLEFT, 0x2F, "["},
    {OBS_KEY_BRACKETRIGHT, 0x30, "]"},
    {OBS_KEY_BACKSLASH, 0x31, "\\"},
    {OBS_KEY_SEMICOLON, 0x33, ";"},
    {OBS_KEY_APOSTROPHE, 0x34, "'"},
    {OBS_KEY_QUOTELEFT, 0x35, "`"},
    {OBS_KEY_COMMA, 0x36, ","},
    {OBS_KEY_PERIOD, 0x37, "."},
    {OBS_KEY_SLASH, 0x38, "/"},
    {OBS_KEY_CAPSLOCK, 0x39, "Caps Lock"},
    {OBS_KEY_PRINT, 0x46, "Print"},
    {OBS_KEY_SCROLLLOCK, 0x47, "Scroll Lock"},
    {OBS_KEY_PAUSE, 0x48, "Pause"},
    {OBS_KEY_INSERT, 0x49, "Insert"},
    {OBS_KEY_HOME, 0x4A, "Home"},
    {OBS_KEY_PAGEUP, 0x4B, "Page Up"},
    {OBS_KEY_DELETE, 0x4C, "Delete"},
    {OBS_KEY_END, 0x4D, "End"},
    {OBS_KEY_PAGEDOWN, 0x4E, "Page Down"},
    {OBS_KEY_RIGHT, 0x4F, "Right"},
    {OBS_KEY_LEFT, 0x50, "Left"},
    {OBS_KEY_DOWN, 0x51, "Down"},
    {OBS_KEY_UP, 0x52, "Up"},
    {OBS_KEY_NUMLOCK, 0x53, "Num Lock"},
    {OBS_KEY_NUMSLASH, 0x54, "Numpad /"},
    {OBS_KEY_NUMASTERISK, 0x55, "Numpad *"},
    {OBS_KEY_NUMMINUS, 0x56, "Numpad -"},
    {OBS_KEY_NUMPLUS, 0x57, "Numpad +"},
    {OBS_KEY_ENTER, 0x58, "Enter"},
    {OBS_KEY_NUMPERIOD, 0x63, "Numpad ."},
    {OBS_KEY_CONTROL, 0xE0, "Control"},
    {OBS_KEY_SHIFT, 0xE1, "Shift"},
    {OBS_KEY_ALT, 0xE2, "Option"},
    {OBS_KEY_META, 0xE3, "Command"},
    {OBS_KEY_CONTROL, 0xE4, "Control"},
    {OBS_KEY_SHIFT, 0xE5, "Shift"},
    {OBS_KEY_ALT, 0xE6, "Option"},
    {OBS_KEY_META, 0xE7, "Command"},
};

#define IOS_KEY_COUNT (sizeof(ios_keys) / sizeof(ios_keys[0]))

bool obs_hotkeys_platform_init(struct obs_core_hotkeys *hotkeys)
{
    hotkeys->platform_context = NULL;
    return true;
}

void obs_hotkeys_platform_free(struct obs_core_hotkeys *hotkeys)
{
    hotkeys->platform_context = NULL;
}

bool obs_hotkeys_platform_is_pressed(obs_hotkeys_platform_t *context, obs_key_t key)
{
    (void) context;
    (void) key;
    return false;
}

void obs_key_to_str(obs_key_t key, struct dstr *dstr)
{
    const char *translation = obs_get_hotkey_translation(key, NULL);
    if (translation) {
        dstr_copy(dstr, translation);
        return;
    }

    if (key >= OBS_KEY_A && key <= OBS_KEY_Z) {
        dstr_printf(dstr, "%c", 'A' + (int) (key - OBS_KEY_A));
    } else if (key >= OBS_KEY_0 && key <= OBS_KEY_9) {
        dstr_printf(dstr, "%d", (int) (key - OBS_KEY_0));
    } else if (key >= OBS_KEY_F1 && key <= OBS_KEY_F12) {
        dstr_printf(dstr, "F%d", (int) (key - OBS_KEY_F1 + 1));
    } else if (key >= OBS_KEY_NUM0 && key <= OBS_KEY_NUM9) {
        dstr_printf(dstr, "Numpad %d", (int) (key - OBS_KEY_NUM0));
    } else {
        for (size_t i = 0; i < IOS_KEY_COUNT; i++) {
            if (ios_keys[i].key == key) {
                dstr_copy(dstr, ios_keys[i].name);
                return;
            }
        }
    }
}

obs_key_t obs_key_from_virtual_key(int sym)
{
    if (sym >= 0x04 && sym <= 0x1D)
        return (obs_key_t) (OBS_KEY_A + (sym - 0x04));
    if (sym >= 0x1E && sym <= 0x26)
        return (obs_key_t) (OBS_KEY_1 + (sym - 0x1E));
    if (sym == 0x27)
        return OBS_KEY_0;
    if (sym >= 0x3A && sym <= 0x45)
        return (obs_key_t) (OBS_KEY_F1 + (sym - 0x3A));
    if (sym >= 0x59 && sym <= 0x61)
        return (obs_key_t) (OBS_KEY_NUM1 + (sym - 0x59));
    if (sym == 0x62)
        return OBS_KEY_NUM0;

    for (size_t i = 0; i < IOS_KEY_COUNT; i++) {
        if (ios_keys[i].code == sym)
            return ios_keys[i].key;
    }

    return OBS_KEY_NONE;
}

int obs_key_to_virtual_key(obs_key_t key)
{
    if (key >= OBS_KEY_A && key <= OBS_KEY_Z)
        return 0x04 + (int) (key - OBS_KEY_A);
    if (key >= OBS_KEY_1 && key <= OBS_KEY_9)
        return 0x1E + (int) (key - OBS_KEY_1);
    if (key == OBS_KEY_0)
        return 0x27;
    if (key >= OBS_KEY_F1 && key <= OBS_KEY_F12)
        return 0x3A + (int) (key - OBS_KEY_F1);
    if (key >= OBS_KEY_NUM1 && key <= OBS_KEY_NUM9)
        return 0x59 + (int) (key - OBS_KEY_NUM1);
    if (key == OBS_KEY_NUM0)
        return 0x62;

    for (size_t i = 0; i < IOS_KEY_COUNT; i++) {
        if (ios_keys[i].key == key)
            return ios_keys[i].code;
    }

    return 0;
}

static inline void add_combo_key(obs_key_t key, struct dstr *str)
{
    struct dstr key_str = {0};

    obs_key_to_str(key, &key_str);

    if (!dstr_is_empty(&key_str)) {
        if (!dstr_is_empty(str))
            dstr_cat(str, " + ");
        dstr_cat_dstr(str, &key_str);
    }

    dstr_free(&key_str);
}

void obs_key_combination_to_str(obs_key_combination_t combination, struct dstr *str)
{
    if ((combination.modifiers & INTERACT_CONTROL_KEY) != 0)
        add_combo_key(OBS_KEY_CONTROL, str);
    if ((combination.modifiers & INTERACT_COMMAND_KEY) != 0)
        add_combo_key(OBS_KEY_META, str);
    if ((combination.modifiers & INTERACT_ALT_KEY) != 0)
        add_combo_key(OBS_KEY_ALT, str);
    if ((combination.modifiers & INTERACT_SHIFT_KEY) != 0)
        add_combo_key(OBS_KEY_SHIFT, str);
    if (combination.key != OBS_KEY_NONE)
        add_combo_key(combination.key, str);
}

void get_desktop_default_id(char **p_id)
{
    *p_id = bstrdup("default");
}
