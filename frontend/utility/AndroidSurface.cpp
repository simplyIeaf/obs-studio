#include "AndroidSurface.hpp"

#include <widgets/OBSQTDisplay.hpp>

#include <QCoreApplication>
#include <QHash>
#include <QJniEnvironment>
#include <QJniObject>
#include <QPointer>

#include <android/native_window_jni.h>

namespace {
constexpr const char *kClass = "com/obsproject/studio/PreviewSurface";

struct Entry {
	QPointer<OBSQTDisplay> display;
	ANativeWindow *window = nullptr;
	WId view = 0;
};

QHash<jlong, Entry> entries;
QHash<OBSQTDisplay *, jlong> ids;
jlong next_id = 1;

void drop_window(Entry &entry)
{
	if (!entry.window)
		return;

	ANativeWindow *window = entry.window;
	entry.window = nullptr;

	if (entry.display) {
		entry.display->ReleaseDisplayAsync([window]() { ANativeWindow_release(window); });
		return;
	}

	ANativeWindow_release(window);
}

void surface_available(JNIEnv *env, jclass, jlong id, jobject surface)
{
	ANativeWindow *window = ANativeWindow_fromSurface(env, surface);
	if (!window)
		return;

	QMetaObject::invokeMethod(
		qApp,
		[id, window]() {
			auto it = entries.find(id);
			if (it == entries.end() || !it->display) {
				ANativeWindow_release(window);
				return;
			}

			drop_window(*it);
			it->window = window;
			it->display->CreateDisplay();
		},
		Qt::QueuedConnection);
}

void surface_destroyed(JNIEnv *, jclass, jlong id)
{
	QMetaObject::invokeMethod(
		qApp,
		[id]() {
			auto it = entries.find(id);
			if (it != entries.end())
				drop_window(*it);
		},
		Qt::QueuedConnection);
}

void register_natives()
{
	static bool registered = false;
	if (registered)
		return;

	QJniEnvironment env;
	registered = env.registerNativeMethods(
		kClass, {{const_cast<char *>("nativeSurfaceAvailable"), const_cast<char *>("(JLandroid/view/Surface;)V"),
			  reinterpret_cast<void *>(surface_available)},
			 {const_cast<char *>("nativeSurfaceDestroyed"), const_cast<char *>("(J)V"),
			  reinterpret_cast<void *>(surface_destroyed)}});
}

void forget(OBSQTDisplay *display)
{
	const jlong id = ids.take(display);
	auto it = entries.find(id);
	if (it == entries.end())
		return;

	if (it->window)
		ANativeWindow_release(it->window);
	entries.erase(it);

	QJniObject::callStaticMethod<void>(kClass, "detach", "(J)V", id);
}
}

void *AndroidSurfaceWindow(OBSQTDisplay *display)
{
	register_natives();

	jlong id = ids.value(display, 0);
	if (!id) {
		id = next_id++;
		ids.insert(display, id);
		entries.insert(id, Entry{display});
		QObject::connect(display, &QObject::destroyed, qApp, [display]() { forget(display); });
	}

	Entry &entry = entries[id];
	const WId view = display->winId();

	if (view && view != entry.view) {
		entry.view = view;
		QJniObject::callStaticMethod<void>(kClass, "attach", "(Landroid/view/View;J)V",
						   reinterpret_cast<jobject>(view), id);
	}

	return entry.window;
}
