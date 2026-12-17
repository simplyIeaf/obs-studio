#include "obs-internal.h"
#include "obs-android.h"
#include "util/threading.h"

#include <android/keycodes.h>
#include <android/log.h>
#include <sys/sysinfo.h>
#include <sys/system_properties.h>
#include <sys/utsname.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>

static struct dstr data_path = {0};
static volatile bool key_states[OBS_KEY_LAST_VALUE];
static volatile bool surfaces_paused;

struct android_key {
	obs_key_t key;
	int code;
	const char *name;
};

static const struct android_key android_keys[] = {
	{OBS_KEY_RETURN, AKEYCODE_ENTER, "Return"},
	{OBS_KEY_ENTER, AKEYCODE_NUMPAD_ENTER, "Enter"},
	{OBS_KEY_ESCAPE, AKEYCODE_ESCAPE, "Escape"},
	{OBS_KEY_TAB, AKEYCODE_TAB, "Tab"},
	{OBS_KEY_BACKSPACE, AKEYCODE_DEL, "Backspace"},
	{OBS_KEY_INSERT, AKEYCODE_INSERT, "Insert"},
	{OBS_KEY_DELETE, AKEYCODE_FORWARD_DEL, "Delete"},
	{OBS_KEY_PAUSE, AKEYCODE_BREAK, "Pause"},
	{OBS_KEY_PRINT, AKEYCODE_SYSRQ, "Print"},
	{OBS_KEY_HOME, AKEYCODE_MOVE_HOME, "Home"},
	{OBS_KEY_END, AKEYCODE_MOVE_END, "End"},
	{OBS_KEY_LEFT, AKEYCODE_DPAD_LEFT, "Left"},
	{OBS_KEY_UP, AKEYCODE_DPAD_UP, "Up"},
	{OBS_KEY_RIGHT, AKEYCODE_DPAD_RIGHT, "Right"},
	{OBS_KEY_DOWN, AKEYCODE_DPAD_DOWN, "Down"},
	{OBS_KEY_PAGEUP, AKEYCODE_PAGE_UP, "Page Up"},
	{OBS_KEY_PAGEDOWN, AKEYCODE_PAGE_DOWN, "Page Down"},
	{OBS_KEY_SHIFT, AKEYCODE_SHIFT_LEFT, "Shift"},
	{OBS_KEY_SHIFT, AKEYCODE_SHIFT_RIGHT, "Shift"},
	{OBS_KEY_CONTROL, AKEYCODE_CTRL_LEFT, "Control"},
	{OBS_KEY_CONTROL, AKEYCODE_CTRL_RIGHT, "Control"},
	{OBS_KEY_META, AKEYCODE_META_LEFT, "Super"},
	{OBS_KEY_META, AKEYCODE_META_RIGHT, "Super"},
	{OBS_KEY_ALT, AKEYCODE_ALT_LEFT, "Alt"},
	{OBS_KEY_ALT, AKEYCODE_ALT_RIGHT, "Alt"},
	{OBS_KEY_CAPSLOCK, AKEYCODE_CAPS_LOCK, "Caps Lock"},
	{OBS_KEY_NUMLOCK, AKEYCODE_NUM_LOCK, "Num Lock"},
	{OBS_KEY_SCROLLLOCK, AKEYCODE_SCROLL_LOCK, "Scroll Lock"},
	{OBS_KEY_MENU, AKEYCODE_MENU, "Menu"},
	{OBS_KEY_SPACE, AKEYCODE_SPACE, "Space"},
	{OBS_KEY_APOSTROPHE, AKEYCODE_APOSTROPHE, "'"},
	{OBS_KEY_COMMA, AKEYCODE_COMMA, ","},
	{OBS_KEY_MINUS, AKEYCODE_MINUS, "-"},
	{OBS_KEY_PERIOD, AKEYCODE_PERIOD, "."},
	{OBS_KEY_SLASH, AKEYCODE_SLASH, "/"},
	{OBS_KEY_SEMICOLON, AKEYCODE_SEMICOLON, ";"},
	{OBS_KEY_EQUAL, AKEYCODE_EQUALS, "="},
	{OBS_KEY_BRACKETLEFT, AKEYCODE_LEFT_BRACKET, "["},
	{OBS_KEY_BACKSLASH, AKEYCODE_BACKSLASH, "\\"},
	{OBS_KEY_BRACKETRIGHT, AKEYCODE_RIGHT_BRACKET, "]"},
	{OBS_KEY_QUOTELEFT, AKEYCODE_GRAVE, "`"},
	{OBS_KEY_NUMSLASH, AKEYCODE_NUMPAD_DIVIDE, "Numpad /"},
	{OBS_KEY_NUMASTERISK, AKEYCODE_NUMPAD_MULTIPLY, "Numpad *"},
	{OBS_KEY_NUMMINUS, AKEYCODE_NUMPAD_SUBTRACT, "Numpad -"},
	{OBS_KEY_NUMPLUS, AKEYCODE_NUMPAD_ADD, "Numpad +"},
	{OBS_KEY_NUMPERIOD, AKEYCODE_NUMPAD_DOT, "Numpad ."},
	{OBS_KEY_NUMCOMMA, AKEYCODE_NUMPAD_COMMA, "Numpad ,"},
	{OBS_KEY_NUMEQUAL, AKEYCODE_NUMPAD_EQUALS, "Numpad ="},
	{OBS_KEY_VOLUMEDOWN, AKEYCODE_VOLUME_DOWN, "Volume Down"},
	{OBS_KEY_VOLUMEUP, AKEYCODE_VOLUME_UP, "Volume Up"},
	{OBS_KEY_VOLUMEMUTE, AKEYCODE_VOLUME_MUTE, "Volume Mute"},
	{OBS_KEY_MEDIATOGGLEPLAYPAUSE, AKEYCODE_MEDIA_PLAY_PAUSE, "Play/Pause"},
	{OBS_KEY_MEDIAPLAY, AKEYCODE_MEDIA_PLAY, "Media Play"},
	{OBS_KEY_MEDIAPAUSE, AKEYCODE_MEDIA_PAUSE, "Media Pause"},
	{OBS_KEY_MEDIASTOP, AKEYCODE_MEDIA_STOP, "Media Stop"},
	{OBS_KEY_MEDIAPREVIOUS, AKEYCODE_MEDIA_PREVIOUS, "Media Previous"},
	{OBS_KEY_MEDIANEXT, AKEYCODE_MEDIA_NEXT, "Media Next"},
	{OBS_KEY_MEDIARECORD, AKEYCODE_MEDIA_RECORD, "Media Record"},
};

#define ANDROID_KEY_COUNT (sizeof(android_keys) / sizeof(android_keys[0]))

const char *get_module_extension(void)
{
	return ".so";
}

void obs_android_set_data_path(const char *path)
{
	dstr_copy(&data_path, path);

	if (!dstr_is_empty(&data_path) && dstr_end(&data_path) != '/')
		dstr_cat_ch(&data_path, '/');
}

char *obs_android_get_data_dir(void)
{
	struct dstr output = {0};

	if (!dstr_is_empty(&data_path)) {
		dstr_copy_dstr(&output, &data_path);
	} else {
		const char *home = getenv("HOME");
		dstr_printf(&output, "%s/obs/", home ? home : "");
	}

	return output.array;
}

char *find_libobs_data_file(const char *file)
{
	struct dstr output = {0};
	char *data_dir = obs_android_get_data_dir();

	dstr_copy(&output, data_dir);
	bfree(data_dir);

	dstr_cat(&output, "libobs/");
	dstr_cat(&output, file);

	if (os_file_exists(output.array))
		return output.array;

	dstr_free(&output);
	return NULL;
}

void log_system_info(void)
{
	char manufacturer[PROP_VALUE_MAX] = {0};
	char model[PROP_VALUE_MAX] = {0};
	char release[PROP_VALUE_MAX] = {0};
	char abi[PROP_VALUE_MAX] = {0};

	__system_property_get("ro.product.manufacturer", manufacturer);
	__system_property_get("ro.product.model", model);
	__system_property_get("ro.build.version.release", release);
	__system_property_get("ro.product.cpu.abi", abi);

	blog(LOG_INFO, "Device: %s %s", manufacturer, model);
	blog(LOG_INFO, "Android Version: %s", release);
	blog(LOG_INFO, "Primary ABI: %s", abi);
	blog(LOG_INFO, "Physical Cores: %d, Logical Cores: %d", os_get_physical_cores(), os_get_logical_cores());

	struct sysinfo info;
	if (sysinfo(&info) == 0)
		blog(LOG_INFO, "Physical Memory: %" PRIu64 "MB Total, %" PRIu64 "MB Free",
		     (uint64_t)info.totalram * info.mem_unit / 1024 / 1024,
		     ((uint64_t)info.freeram + (uint64_t)info.bufferram) * info.mem_unit / 1024 / 1024);

	struct utsname name;
	if (uname(&name) == 0)
		blog(LOG_INFO, "Kernel Version: %s %s", name.sysname, name.release);
}

void obs_android_set_key_state(obs_key_combination_t combination, bool pressed)
{
	uint32_t modifiers = combination.modifiers;

	os_atomic_set_bool(&key_states[OBS_KEY_SHIFT], (modifiers & INTERACT_SHIFT_KEY) != 0);
	os_atomic_set_bool(&key_states[OBS_KEY_CONTROL], (modifiers & INTERACT_CONTROL_KEY) != 0);
	os_atomic_set_bool(&key_states[OBS_KEY_ALT], (modifiers & INTERACT_ALT_KEY) != 0);
	os_atomic_set_bool(&key_states[OBS_KEY_META], (modifiers & INTERACT_COMMAND_KEY) != 0);

	if (combination.key > OBS_KEY_NONE && combination.key < OBS_KEY_LAST_VALUE)
		os_atomic_set_bool(&key_states[combination.key], pressed);
}

void obs_android_reset_key_states(void)
{
	for (size_t i = 0; i < OBS_KEY_LAST_VALUE; i++)
		os_atomic_set_bool(&key_states[i], false);
}

bool obs_hotkeys_platform_init(struct obs_core_hotkeys *hotkeys)
{
	hotkeys->platform_context = NULL;
	obs_android_reset_key_states();
	return true;
}

void obs_hotkeys_platform_free(struct obs_core_hotkeys *hotkeys)
{
	hotkeys->platform_context = NULL;
	obs_android_reset_key_states();
}

bool obs_hotkeys_platform_is_pressed(obs_hotkeys_platform_t *context, obs_key_t key)
{
	UNUSED_PARAMETER(context);

	if (key <= OBS_KEY_NONE || key >= OBS_KEY_LAST_VALUE)
		return false;

	return os_atomic_load_bool(&key_states[key]);
}

void obs_key_to_str(obs_key_t key, struct dstr *dstr)
{
	const char *translation = obs_get_hotkey_translation(key, NULL);
	if (translation) {
		dstr_copy(dstr, translation);
		return;
	}

	if (key >= OBS_KEY_A && key <= OBS_KEY_Z) {
		dstr_printf(dstr, "%c", 'A' + (int)(key - OBS_KEY_A));
	} else if (key >= OBS_KEY_0 && key <= OBS_KEY_9) {
		dstr_printf(dstr, "%d", (int)(key - OBS_KEY_0));
	} else if (key >= OBS_KEY_F1 && key <= OBS_KEY_F12) {
		dstr_printf(dstr, "F%d", (int)(key - OBS_KEY_F1 + 1));
	} else if (key >= OBS_KEY_NUM0 && key <= OBS_KEY_NUM9) {
		dstr_printf(dstr, "Numpad %d", (int)(key - OBS_KEY_NUM0));
	} else if (key >= OBS_KEY_MOUSE1 && key <= OBS_KEY_MOUSE29) {
		dstr_printf(dstr, "Mouse %d", (int)(key - OBS_KEY_MOUSE1 + 1));
	} else {
		for (size_t i = 0; i < ANDROID_KEY_COUNT; i++) {
			if (android_keys[i].key == key) {
				dstr_copy(dstr, android_keys[i].name);
				return;
			}
		}
	}
}

obs_key_t obs_key_from_virtual_key(int sym)
{
	if (sym >= AKEYCODE_A && sym <= AKEYCODE_Z)
		return (obs_key_t)(OBS_KEY_A + (sym - AKEYCODE_A));
	if (sym >= AKEYCODE_0 && sym <= AKEYCODE_9)
		return (obs_key_t)(OBS_KEY_0 + (sym - AKEYCODE_0));
	if (sym >= AKEYCODE_F1 && sym <= AKEYCODE_F12)
		return (obs_key_t)(OBS_KEY_F1 + (sym - AKEYCODE_F1));
	if (sym >= AKEYCODE_NUMPAD_0 && sym <= AKEYCODE_NUMPAD_9)
		return (obs_key_t)(OBS_KEY_NUM0 + (sym - AKEYCODE_NUMPAD_0));

	for (size_t i = 0; i < ANDROID_KEY_COUNT; i++) {
		if (android_keys[i].code == sym)
			return android_keys[i].key;
	}

	return OBS_KEY_NONE;
}

int obs_key_to_virtual_key(obs_key_t key)
{
	if (key >= OBS_KEY_A && key <= OBS_KEY_Z)
		return AKEYCODE_A + (int)(key - OBS_KEY_A);
	if (key >= OBS_KEY_0 && key <= OBS_KEY_9)
		return AKEYCODE_0 + (int)(key - OBS_KEY_0);
	if (key >= OBS_KEY_F1 && key <= OBS_KEY_F12)
		return AKEYCODE_F1 + (int)(key - OBS_KEY_F1);
	if (key >= OBS_KEY_NUM0 && key <= OBS_KEY_NUM9)
		return AKEYCODE_NUMPAD_0 + (int)(key - OBS_KEY_NUM0);

	for (size_t i = 0; i < ANDROID_KEY_COUNT; i++) {
		if (android_keys[i].key == key)
			return android_keys[i].code;
	}

	return AKEYCODE_UNKNOWN;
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

void obs_android_set_surfaces_paused(bool paused)
{
	surfaces_paused = paused;
}

bool obs_android_surfaces_paused(void)
{
	return surfaces_paused;
}

static void (*volatile keepalive_callback)(bool active);

void obs_android_set_keepalive_callback(void (*callback)(bool active))
{
	keepalive_callback = callback;
}

void obs_android_keepalive(bool active)
{
	void (*callback)(bool) = keepalive_callback;
	if (callback)
		callback(active);
}
