#include "platform.hpp"

#include <OBSApp.hpp>
#include <obs-android.h>

#include <util/bmem.h>
#include <util/platform.h>

#include <string.h>

#include <QJniObject>
#include <QLocale>
#include <QWidget>

#include <unistd.h>

using std::string;
using std::vector;

void SetUploadNetworkPolicy(const char *mode)
{
	int policy = OS_NETWORK_WIFI;
	if (mode && strcmp(mode, "auto") == 0)
		policy = OS_NETWORK_AUTO;
	else if (mode && strcmp(mode, "cellular") == 0)
		policy = OS_NETWORK_CELLULAR;

	os_network_set_policy(policy);
	QJniObject::callStaticMethod<void>("com/obsproject/studio/ObsCapture", "setUploadMode", "(I)V", (jint)policy);
}

bool NetworkHasCellular()
{
	return QJniObject::callStaticMethod<jboolean>("com/obsproject/studio/ObsCapture", "hasCellular", "()Z");
}

bool GetDataFilePath(const char *data, string &output)
{
	char *data_dir = obs_android_get_data_dir();
	output = string(data_dir) + "obs-studio/" + data;
	bfree(data_dir);

	return access(output.c_str(), R_OK) == 0;
}

string GetDefaultVideoSavePath()
{
	const char *path = getenv("OBS_ANDROID_VIDEO_DIR");
	if (!path || !*path)
		path = getenv("HOME");

	return path ? string(path) : string();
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
	return false;
}

void CheckIfAlreadyRunning(bool &already_running)
{
	already_running = false;
}

void AndroidAppReady()
{
	QJniObject::callStaticMethod<void>("com/obsproject/studio/ObsActivity", "appReady", "()V");
}
