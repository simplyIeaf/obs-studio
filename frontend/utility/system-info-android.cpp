#include "system-info.hpp"

#include <obs.h>
#include <util/platform.h>

#include <sys/system_properties.h>
#include <sys/utsname.h>

#include <cstring>
#include <fstream>
#include <string>

namespace {
std::string property(const char *name)
{
	char value[PROP_VALUE_MAX] = {};
	__system_property_get(name, value);
	return value;
}

uint32_t cpu_frequency()
{
	std::ifstream file("/sys/devices/system/cpu/cpu0/cpufreq/cpuinfo_max_freq");
	uint32_t khz = 0;

	if (file >> khz)
		return khz / 1000;

	return 0;
}
}

void system_info(GoLiveApi::Capabilities &capabilities)
{
	GoLiveApi::Gpu gpu;

	obs_enter_graphics();
	gpu.model = gs_get_renderer();
	gpu.driver_version = gs_get_driver_version();
	obs_leave_graphics();

	gpu.vendor_id = 0;
	gpu.device_id = 0;
	gpu.dedicated_video_memory = 0;
	gpu.shared_system_memory = 0;
	capabilities.gpu = std::vector<GoLiveApi::Gpu>{gpu};

	auto &cpu = capabilities.cpu;
	cpu.physical_cores = os_get_physical_cores();
	cpu.logical_cores = os_get_logical_cores();
	cpu.name = property("ro.soc.model");
	cpu.speed = cpu_frequency();

	auto &memory = capabilities.memory;
	memory.total = os_get_sys_total_size();
	memory.free = os_get_sys_free_size();

	auto &system = capabilities.system;
	system.name = "Android";
	system.release = property("ro.build.version.release");

	struct utsname info;
	if (uname(&info) == 0) {
		system.bits = strstr(info.machine, "64") ? 64 : 32;
		system.arm = strstr(info.machine, "aarch") || strstr(info.machine, "arm");
		system.version = std::string(info.sysname) + " " + info.release;
	} else {
		system.version = "unknown";
	}

	system.armEmulation = os_get_emulation_status();
}
