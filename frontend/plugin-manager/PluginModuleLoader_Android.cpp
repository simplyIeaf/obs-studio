#include "PluginModuleLoader.hpp"
#include "PluginManager.hpp"

#include <obs.h>

#include <filesystem>
#include <string>
#include <string_view>

#ifdef OBS_IOS
#include <utility/platform.hpp>
#endif

using State = OBS::PluginManager::State;

constexpr std::string_view kModulePathSuffix{"/%module%/"};
constexpr std::string_view kModuleDataPathSuffix{"/%module%/data/"};

namespace {
std::string mobilePluginRoot()
{
#ifdef OBS_IOS
	return GetIOSPluginDirectory();
#else
	return getEnvironmentVariable(kPathVariable);
#endif
}
} // namespace

namespace OBS {
State PluginManager::loadPlugins(bool)
{
	std::string root = mobilePluginRoot();
	if (root.empty() || !std::filesystem::is_directory(root))
		return State::Success;

	std::string binaryPath{root};
	std::string dataPath{root};
	binaryPath.append(kModulePathSuffix);
	dataPath.append(kModuleDataPathSuffix);

	ModuleLoadInfo info = {.path_info = {.binary = binaryPath.c_str(), .data = dataPath.c_str()},
			       .type = OBS_MODULE_TYPE_PLUGIN,
			       .name = nullptr};

	int failed = loadPluginsByInfo(info, failedModules_);
	return failed > 0 ? State::PartialFailure : State::Success;
}

State PluginManager::loadLegacyPlugins(bool)
{
	return State::Success;
}
} // namespace OBS
