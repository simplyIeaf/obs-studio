#include "obs-core-modules.h"
#include "obs-android.h"

#include <obs-internal.h>
#include <obs.h>
#include <util/dstr.h>
#include <util/platform.h>

#include <dlfcn.h>
#include <string.h>

void load_core_modules(obs_find_module_callback2_t callback, void *data)
{
	Dl_info library;

	if (!dladdr((const void *)load_core_modules, &library) || !library.dli_fname) {
		blog(LOG_ERROR, "Failed to locate the libobs library directory");
		return;
	}

	const char *slash = strrchr(library.dli_fname, '/');
	if (!slash) {
		blog(LOG_ERROR, "Failed to locate the libobs library directory");
		return;
	}

	size_t directory_length = (size_t)(slash - library.dli_fname) + 1;
	char *data_dir = obs_android_get_data_dir();

	for (unsigned int i = 0; i < obs_core_modules_count; i++) {
		const char *name = obs_core_modules[i];
		struct dstr bin_path = {0};
		struct dstr data_path = {0};

		dstr_ncopy(&bin_path, library.dli_fname, directory_length);
		dstr_catf(&bin_path, "lib%s.so", name);

		dstr_printf(&data_path, "%sobs-modules/core/%s", data_dir, name);

		struct obs_module_info2 module_info = {.bin_path = bin_path.array,
						       .data_path = data_path.array,
						       .name = name,
						       .type = OBS_MODULE_TYPE_CORE};

		callback(data, &module_info);

		dstr_free(&bin_path);
		dstr_free(&data_path);
	}

	bfree(data_dir);
}
