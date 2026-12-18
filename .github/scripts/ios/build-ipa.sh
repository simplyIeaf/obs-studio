#!/usr/bin/env bash
set -euo pipefail

: "${QT_IOS:?QT_IOS must point to the Qt for iOS kit}"
: "${QT_HOST_PATH:?QT_HOST_PATH must point to the desktop Qt kit}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
DEPS="${OBS_IOS_DEPS:-$ROOT/ios-deps}/arm64"
EXTRA_DEPS="${OBS_IOS_EXTRA_DEPS:-$ROOT/ios-deps-extra}/arm64"
VERSION="${OBS_VERSION:-$(sed -n 's/^version *= *"\(.*\)"/\1/p' "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/version.toml" | head -n1)}"
VERSION="${VERSION:-1.0.0}"
BUILD="$ROOT/build_ios"
STAGE="$BUILD/stage"
OUTPUT="$ROOT/dist"
APP_NAME=OBSStudio

export PKG_CONFIG_LIBDIR="$DEPS/lib/pkgconfig"
export PKG_CONFIG_PATH=

rm -rf "$STAGE"
mkdir -p "$BUILD" "$OUTPUT"

cd "$ROOT"
cmake --preset ios \
	-DCMAKE_TOOLCHAIN_FILE="$QT_IOS/lib/cmake/Qt6/qt.toolchain.cmake" \
	-DQT_HOST_PATH="$QT_HOST_PATH" \
	-DCMAKE_PREFIX_PATH="$DEPS;$EXTRA_DEPS" \
	-DCMAKE_FIND_ROOT_PATH="$DEPS;$EXTRA_DEPS" \
	-DOBS_VERSION_OVERRIDE="$VERSION"

BUILD_LOG="$BUILD/build.log"
ERROR_PATTERN="error:|fatal error:|undefined symbol|ld: |Undefined symbols|referenced from|not found for architecture"
if ! cmake --build "$BUILD" --config Release --parallel "$(sysctl -n hw.ncpu)" \
	>"$BUILD_LOG" 2>&1; then
	echo "==== full build failed, building each target separately to collect all errors ===="
	PROJECT="$(find "$BUILD" -maxdepth 1 -name '*.xcodeproj' | head -n 1)"
	ALL_LOG="$BUILD/all-targets.log"
	: >"$ALL_LOG"
	TARGETS="$(xcodebuild -list -project "$PROJECT" 2>/dev/null |
		awk '/Targets:/{t=1;next} /Build Configurations:|Schemes:/{t=0} t&&NF{gsub(/^[ \t]+/,"");print}' |
		grep -Ev '^(ALL_BUILD|ZERO_CHECK|INSTALL|PACKAGE|RUN_TESTS)$' || true)"
	FAILED_TARGETS=""
	for target in $TARGETS; do
		if ! cmake --build "$BUILD" --config Release --target "$target" --parallel "$(sysctl -n hw.ncpu)" \
			>>"$ALL_LOG" 2>&1; then
			FAILED_TARGETS="$FAILED_TARGETS $target"
		fi
	done
	echo "==== compile errors ===="
	grep -hE "$ERROR_PATTERN" "$BUILD_LOG" "$ALL_LOG" | sort -u | head -n 300
	echo "==== failed targets ===="
	echo "$FAILED_TARGETS" | tr ' ' '\n' | sed '/^$/d'
	exit 1
fi
cmake --install "$BUILD" --config Release --prefix "$STAGE"

APP="$STAGE/$APP_NAME.app"
test -d "$APP" || { echo "app bundle was not installed" >&2; exit 1; }

mkdir -p "$APP/Frameworks"
find "$STAGE/Frameworks" -maxdepth 1 -name '*.dylib' \( -type f -o -type l \) -exec cp -L {} "$APP/Frameworks/" \;
find "$DEPS/lib" -maxdepth 1 -name '*.dylib' \( -type f -o -type l \) -exec cp -L {} "$APP/Frameworks/" \;

cp "$ROOT"/frontend/cmake/ios-icons/SplashLogo.png "$ROOT"/frontend/cmake/ios-icons/AppIcon60x60*.png "$ROOT"/frontend/cmake/ios-icons/AppIcon76x76*.png "$ROOT"/frontend/cmake/ios-icons/AppIcon83.5x83.5*.png "$APP/"

rm -rf "$APP/obs"
cp -R "$STAGE/obs" "$APP/obs"

curl -fsSL --retry 5 -o "$APP/obs/cacert.pem" https://curl.se/ca/cacert.pem

for library in libobs.dylib libobs-metal.dylib libobs-frontend-api.dylib libios-capture.dylib libobs-ffmpeg.dylib \
	libobs-outputs.dylib libobs-x264.dylib libobs-filters.dylib libobs-transitions.dylib libimage-source.dylib \
	librtmp-services.dylib libmac-videotoolbox.dylib libavcodec.dylib; do
	if ! find "$APP/Frameworks" -maxdepth 1 -name "${library%.dylib}*.dylib" | grep -q .; then
		echo "missing $library" >&2
		find "$APP/Frameworks" -maxdepth 1 -name '*.dylib' >&2
		exit 1
	fi
done

test -d "$APP/PlugIns/OBSBroadcast.appex" || { echo "missing broadcast extension" >&2; exit 1; }
test -d "$APP/obs/obs-studio/locale" || { echo "missing frontend data" >&2; exit 1; }
test -d "$APP/obs/libobs" || { echo "missing libobs data" >&2; exit 1; }

EXE="$APP/$APP_NAME"
test -f "$EXE" || EXE="$(find "$APP" -maxdepth 1 -type f -perm -u+x | head -n 1)"
echo "==== main executable: $EXE ===="
otool -l "$EXE" | grep -A2 LC_RPATH || echo "no LC_RPATH in main executable"
otool -L "$EXE" || true
echo "==== checking @rpath dependencies ===="
while IFS= read -r binary; do
	deps="$(otool -L "$binary" 2>/dev/null | tail -n +2 | awk '{print $1}' | grep '^@rpath/' || true)"
	for dep in $deps; do
		if ! find "$APP" -name "$(basename "$dep")" | grep -q .; then
			echo "UNRESOLVED: $(basename "$binary") needs $dep"
		fi
	done
done < <(find "$APP" -type f \( -name '*.dylib' -o -path "$EXE" -o -path '*.appex/OBSBroadcast' \))
echo "==== dependency check done ===="

cp "$ROOT/frontend/cmake/templates/OBS.entitlements" "$OUTPUT/OBS.entitlements"

find "$APP/Frameworks" -name '*.dylib' -exec codesign --force --sign - {} \;
codesign --force --sign - "$APP/PlugIns/OBSBroadcast.appex"
codesign --force --sign - --entitlements "$OUTPUT/OBS.entitlements" "$APP" ||
	echo "ad-hoc signing with entitlements failed" >&2

IPA="$OUTPUT/obs-studio-v$VERSION.ipa"
rm -rf "$BUILD/ipa" "$IPA"
mkdir -p "$BUILD/ipa/Payload"
cp -R "$APP" "$BUILD/ipa/Payload/"
(cd "$BUILD/ipa" && zip -qry "$IPA" Payload)

echo "created $IPA"
