#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <dirent.h>
#include <sys/stat.h>
#include <pthread.h>

#include <util/base.h>
#include <util/dstr.h>
#include <util/darray.h>
#include <util/platform.h>

#include "find-font.h"
#include "text-freetype2.h"

struct mobile_font {
	char *family;
	char *style;
	char *path;
	FT_Long index;
	bool bold;
	bool italic;
};

static DARRAY(struct mobile_font) fonts;
static pthread_mutex_t fonts_mutex = PTHREAD_MUTEX_INITIALIZER;
static bool fonts_loaded;

static bool is_font_file(const char *name)
{
	const char *ext = strrchr(name, '.');
	if (!ext)
		return false;
	return !strcasecmp(ext, ".ttf") || !strcasecmp(ext, ".otf") || !strcasecmp(ext, ".ttc") ||
	       !strcasecmp(ext, ".otc");
}

static void add_face(const char *path, FT_Long index)
{
	FT_Face face = NULL;
	if (FT_New_Face(ft2_lib, path, index, &face) != 0 || !face)
		return;

	if (face->family_name) {
		struct mobile_font font = {0};
		font.family = bstrdup(face->family_name);
		font.style = bstrdup(face->style_name ? face->style_name : "Regular");
		font.path = bstrdup(path);
		font.index = index;
		font.bold = !!(face->style_flags & FT_STYLE_FLAG_BOLD);
		font.italic = !!(face->style_flags & FT_STYLE_FLAG_ITALIC);
		da_push_back(fonts, &font);
	}

	FT_Done_Face(face);
}

static void add_file(const char *path)
{
	FT_Face face = NULL;
	if (FT_New_Face(ft2_lib, path, -1, &face) != 0 || !face)
		return;

	FT_Long count = face->num_faces;
	FT_Done_Face(face);

	if (count < 1)
		count = 1;
	for (FT_Long i = 0; i < count; i++)
		add_face(path, i);
}

static void scan_directory(const char *directory, int depth)
{
	DIR *dir = opendir(directory);
	if (!dir)
		return;

	struct dirent *entry;
	while ((entry = readdir(dir)) != NULL) {
		if (entry->d_name[0] == '.')
			continue;

		struct dstr path = {0};
		dstr_printf(&path, "%s/%s", directory, entry->d_name);

		struct stat info;
		if (stat(path.array, &info) == 0) {
			if (S_ISDIR(info.st_mode)) {
				if (depth > 0)
					scan_directory(path.array, depth - 1);
			} else if (is_font_file(entry->d_name)) {
				add_file(path.array);
			}
		}

		dstr_free(&path);
	}

	closedir(dir);
}

static void load_fonts(void)
{
	if (fonts_loaded)
		return;
	fonts_loaded = true;

#ifdef __ANDROID__
	const char *directories[] = {"/system/fonts", "/system_ext/fonts", "/product/fonts", "/vendor/fonts"};
#else
	const char *directories[] = {"/System/Library/Fonts", "/System/Library/Fonts/Core",
				     "/System/Library/Fonts/CoreUI", "/System/Library/Fonts/LanguageSupport",
				     "/Library/Fonts"};
#endif

	for (size_t i = 0; i < sizeof(directories) / sizeof(directories[0]); i++)
		scan_directory(directories[i], 1);

	const char *home = getenv("HOME");
	if (home && *home) {
		struct dstr user = {0};
#ifdef __ANDROID__
		dstr_printf(&user, "%s/fonts", home);
#else
		dstr_printf(&user, "%s/Documents/fonts", home);
#endif
		scan_directory(user.array, 2);
		dstr_free(&user);
	}
}

void free_os_font_list(void)
{
	pthread_mutex_lock(&fonts_mutex);
	for (size_t i = 0; i < fonts.num; i++) {
		bfree(fonts.array[i].family);
		bfree(fonts.array[i].style);
		bfree(fonts.array[i].path);
	}
	da_free(fonts);
	fonts_loaded = false;
	pthread_mutex_unlock(&fonts_mutex);
}

bool load_cached_os_font_list(void)
{
	return true;
}

void load_os_font_list(void)
{
	pthread_mutex_lock(&fonts_mutex);
	load_fonts();
	pthread_mutex_unlock(&fonts_mutex);
}

static const struct mobile_font *find_match(const char *family, const char *style, bool bold, bool italic)
{
	const struct mobile_font *family_match = NULL;
	const struct mobile_font *flag_match = NULL;

	for (size_t i = 0; i < fonts.num; i++) {
		const struct mobile_font *font = &fonts.array[i];
		if (strcasecmp(font->family, family) != 0)
			continue;

		if (style && *style && !strcasecmp(font->style, style))
			return font;

		if (!family_match)
			family_match = font;
		if (!flag_match && font->bold == bold && font->italic == italic)
			flag_match = font;
	}

	return flag_match ? flag_match : family_match;
}

const char *get_font_path(const char *family, uint16_t size, const char *style, uint32_t flags, FT_Long *idx)
{
	UNUSED_PARAMETER(size);

	bool bold = !!(flags & OBS_FONT_BOLD);
	bool italic = !!(flags & OBS_FONT_ITALIC);
	static __thread char result[1024];

	pthread_mutex_lock(&fonts_mutex);
	load_fonts();

	const struct mobile_font *match = family ? find_match(family, style, bold, italic) : NULL;

	if (!match) {
#ifdef __ANDROID__
		static const char *fallbacks[] = {"Roboto", "Noto Sans", "Droid Sans"};
#else
		static const char *fallbacks[] = {"Helvetica Neue", "Helvetica", "SF Pro", "Arial"};
#endif
		for (size_t i = 0; i < sizeof(fallbacks) / sizeof(fallbacks[0]) && !match; i++)
			match = find_match(fallbacks[i], style, bold, italic);
		if (!match && fonts.num)
			match = &fonts.array[0];
		if (match)
			blog(LOG_WARNING, "no matching font for '%s' found, using '%s'", family ? family : "",
			     match->family);
	}

	bool success = false;
	if (match) {
		strncpy(result, match->path, sizeof(result) - 1);
		result[sizeof(result) - 1] = 0;
		*idx = match->index;
		success = true;
	}

	pthread_mutex_unlock(&fonts_mutex);
	return success ? result : NULL;
}
