/******************************************************************************
    Copyright (C) 2023 by Lain Bailey <lain@obsproject.com>

    This program is free software: you can redistribute it and/or modify
    it under the terms of the GNU General Public License as published by
    the Free Software Foundation, either version 2 of the License, or
    (at your option) any later version.

    This program is distributed in the hope that it will be useful,
    but WITHOUT ANY WARRANTY; without even the implied warranty of
    MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
    GNU General Public License for more details.

    You should have received a copy of the GNU General Public License
    along with this program.  If not, see <http://www.gnu.org/licenses/>.
******************************************************************************/

#pragma once

#include <util/c99defs.h>

#include <algorithm>
#include <string>
#include <vector>

class QWidget;

/* Gets the path of obs-studio specific data files (such as locale) */
bool GetDataFilePath(const char *data, std::string &path);

std::string GetDefaultVideoSavePath();

std::vector<std::string> GetPreferredLocales();

bool IsAlwaysOnTop(QWidget *window);
void SetAlwaysOnTop(QWidget *window, bool enable);

bool SetDisplayAffinitySupported(void);

bool HighContrastEnabled();

enum TaskbarOverlayStatus {
	TaskbarOverlayStatusInactive,
	TaskbarOverlayStatusActive,
	TaskbarOverlayStatusPaused,
};
void TaskbarOverlayInit();
void TaskbarOverlaySetStatus(TaskbarOverlayStatus status);

#ifdef _WIN32
class RunOnceMutex;
RunOnceMutex
#else
void
#endif
CheckIfAlreadyRunning(bool &already_running);

#ifdef _WIN32
uint32_t GetWindowsVersion();
uint32_t GetWindowsBuild();
void SetProcessPriority(const char *priority);
void SetWin32DropStyle(QWidget *window);
bool DisableAudioDucking(bool disable);

struct RunOnceMutexData;

class RunOnceMutex {
	RunOnceMutexData *data = nullptr;

public:
	RunOnceMutex(RunOnceMutexData *data_) : data(data_) {}
	RunOnceMutex(const RunOnceMutex &rom) = delete;
	RunOnceMutex(RunOnceMutex &&rom);
	~RunOnceMutex();

	RunOnceMutex &operator=(const RunOnceMutex &rom) = delete;
	RunOnceMutex &operator=(RunOnceMutex &&rom);
};

bool IsRunningOnWine();
#endif

#ifdef __APPLE__
typedef enum {
	kAudioDeviceAccess = 0,
	kVideoDeviceAccess = 1,
	kScreenCapture = 2,
	kInputMonitoring = 3
} MacPermissionType;

typedef enum {
	kPermissionNotDetermined = 0,
	kPermissionRestricted = 1,
	kPermissionDenied = 2,
	kPermissionAuthorized = 3,
} MacPermissionStatus;

void EnableOSXVSync(bool enable);
void EnableOSXDockIcon(bool enable);
bool isInBundle();
void InstallNSApplicationSubclass();
void InstallNSThreadLocks();
void disableColorSpaceConversion(QWidget *window);
void SetMacOSDarkMode(bool dark);

MacPermissionStatus CheckPermissionWithPrompt(MacPermissionType type, bool prompt_for_permission);
#define CheckPermission(x) CheckPermissionWithPrompt(x, false)
#define RequestPermission(x) CheckPermissionWithPrompt(x, true)
void OpenMacOSPrivacyPreferences(const char *tab);
#endif

#if defined(__ANDROID__) || defined(OBS_IOS)
void SetUploadNetworkPolicy(const char *mode);
bool NetworkHasCellular();

constexpr int kUIScaleMinPercent = 50;
constexpr int kUIScaleMaxPercent = 150;
constexpr int kUIScaleDefaultPercent = 100;

inline bool &TouchTabletClass()
{
	static bool tablet = false;
	return tablet;
}

inline double ComputeTouchUIScale(double longEdgeDp, double shortEdgeDp)
{
	if (longEdgeDp <= 0.0 || shortEdgeDp <= 0.0)
		return 1.0;

	TouchTabletClass() = shortEdgeDp >= 600.0;

	const double comfortable = shortEdgeDp >= 600.0 ? 1.25 : 1.0;
	const double fit = std::min(longEdgeDp / 900.0, shortEdgeDp / 440.0);
	return std::max(0.5, std::min(comfortable, fit));
}

inline double ApplyUIScalePercent(double autoScale, int percent)
{
	percent = std::min(kUIScaleMaxPercent, std::max(kUIScaleMinPercent, percent));
	return std::min(2.5, std::max(0.35, autoScale * percent / 100.0));
}
#endif

#ifdef __ANDROID__
void AndroidAppReady();
#endif

#ifdef OBS_IOS
std::string GetIOSPluginDirectory();
std::string PickIOSMedia(bool images, bool videos);
double GetIOSUIScale();
void IOSShowSplash();
void IOSHideSplash();
#endif
