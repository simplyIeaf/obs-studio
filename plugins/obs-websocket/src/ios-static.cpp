#include <obs-module.h>
#include <obs.h>

extern "C" uint32_t obs_module_ver(void);
extern "C" void obs_module_set_pointer(obs_module_t *module);

extern "C" void obs_websocket_register_static(void)
{
	static const struct obs_static_module_exports exports = {
		obs_module_load,
		obs_module_unload,
		obs_module_post_load,
		obs_module_set_locale,
		obs_module_free_locale,
		obs_module_get_string,
		obs_module_ver,
		obs_module_set_pointer,
		obs_module_name,
		obs_module_description,
		nullptr,
	};

	obs_register_static_module("obs-websocket", &exports);
}
