#!/usr/bin/env bash
set -euo pipefail

ABI="${1:?usage: build-apk.sh <arm64-v8a|armeabi-v7a|x86_64|x86>}"
: "${ANDROID_NDK_HOME:?ANDROID_NDK_HOME is not set}"
: "${ANDROID_SDK_ROOT:?ANDROID_SDK_ROOT is not set}"
: "${QT_ANDROID:?QT_ANDROID must point to the Qt for Android kit of this ABI}"
: "${QT_HOST_PATH:?QT_HOST_PATH must point to the desktop Qt kit}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
export OBS_ANDROID_DEPS="${OBS_ANDROID_DEPS:-$ROOT/android-deps}"
DEPS="$OBS_ANDROID_DEPS/$ABI"
EXTRA_DEPS="${OBS_ANDROID_EXTRA_DEPS:-$ROOT/android-deps-extra}/$ABI"
VERSION="${OBS_VERSION:-$(sed -n 's/^version *= *"\(.*\)"/\1/p' "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/version.toml" | head -n1)}"
VERSION="${VERSION:-1.0.0}"
PRESET="android-$ABI"
BUILD="$ROOT/build_android_$PRESET"
PACKAGE="$BUILD/android-package"
STAGE="$BUILD/stage"
OUTPUT="$ROOT/dist"

export PKG_CONFIG_LIBDIR="$DEPS/lib/pkgconfig"
export PKG_CONFIG_PATH=

rm -rf "$PACKAGE" "$STAGE"
if [ -d "$BUILD" ]; then
	find "$BUILD" -type d -name 'android-build*' -prune -exec rm -rf {} +
fi
mkdir -p "$BUILD" "$OUTPUT"
cp -r "$ROOT/frontend/android" "$PACKAGE"

cd "$ROOT"
cmake --preset "$PRESET" \
	-DCMAKE_TOOLCHAIN_FILE="$QT_ANDROID/lib/cmake/Qt6/qt.toolchain.cmake" \
	-DQT_CHAINLOAD_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
	-DQT_HOST_PATH="$QT_HOST_PATH" \
	-DANDROID_SDK_ROOT="$ANDROID_SDK_ROOT" \
	-DANDROID_NDK_ROOT="$ANDROID_NDK_HOME" \
	-DCMAKE_PREFIX_PATH="$DEPS;$EXTRA_DEPS" \
	-DCMAKE_FIND_ROOT_PATH="$DEPS;$EXTRA_DEPS" \
	-DOBS_ANDROID_PACKAGE_DIR="$PACKAGE" \
	-DOBS_VERSION_OVERRIDE="$VERSION" \
	-DQT_NO_GLOBAL_APK_TARGET_PART_OF_ALL=ON

cmake --build "$BUILD" --parallel "$(nproc)"
cmake --install "$BUILD" --prefix "$STAGE"

mkdir -p "$PACKAGE/libs/$ABI" "$PACKAGE/assets"
find "$STAGE/lib/$ABI" -maxdepth 1 -name '*.so' ! -name 'libobs-studio*' -exec cp {} "$PACKAGE/libs/$ABI/" \;
find "$DEPS/lib" -maxdepth 1 -name '*.so' -exec cp -L {} "$PACKAGE/libs/$ABI/" \;
cp -r "$STAGE/assets/obs" "$PACKAGE/assets/obs"

for library in libobs.so libobs-opengl.so libandroid-capture.so libobs-ffmpeg.so libobs-ffmpeg-mux.so \
	libobs-outputs.so libobs-x264.so libobs-filters.so libobs-transitions.so libimage-source.so \
	librtmp-services.so libavcodec.so; do
	test -f "$PACKAGE/libs/$ABI/$library" || { echo "missing $library" >&2; exit 1; }
done

for attempt in 1 2 3 4 5; do
	cmake --build "$BUILD" --target apk && break
	[ "$attempt" -lt 5 ] || exit 1
	sleep $((attempt * 60))
done

APK="$(find "$BUILD" -name '*.apk' -printf '%T@ %p\n' | sort -nr | head -n 1 | cut -d' ' -f2-)"
test -n "$APK" || { echo "no APK was produced" >&2; exit 1; }

CONTENTS="$(unzip -Z1 "$APK")"
for entry in "lib/$ABI/libobs-studio_$ABI.so" "lib/$ABI/libandroid-capture.so" "lib/$ABI/libobs.so" \
	"lib/$ABI/libobs-opengl.so" "lib/$ABI/libavcodec.so" assets/obs/libobs/default.effect \
	assets/obs/obs-studio/locale.ini assets/obs/obs-studio/locale/en-US.ini; do
	grep -Fqx "$entry" <<<"$CONTENTS" || { echo "APK is missing $entry" >&2; exit 1; }
done

GRADLEW="$(find "$BUILD" -name gradlew -type f | head -n 1)"
test -n "$GRADLEW" || { echo "no gradle project was found" >&2; exit 1; }
PROJECT="$(dirname "$GRADLEW")"
case "$APK" in
*/release/*) VARIANT=Release ;;
*) VARIANT=Debug ;;
esac

HANDOFF="$ROOT/handoff"
mkdir -p "$HANDOFF"
echo "$VARIANT" >"$PROJECT/obs-variant.txt"
tar -C "$ROOT" --exclude='build' --exclude='.gradle' \
	-cf "$HANDOFF/project-$ABI.tar" "${PROJECT#$ROOT/}" "${PACKAGE#$ROOT/}"
echo "$HANDOFF/project-$ABI.tar"
