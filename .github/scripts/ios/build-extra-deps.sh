#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
PREFIX="${OBS_IOS_EXTRA_DEPS:-$ROOT/ios-deps-extra}/arm64"
BASE="${OBS_IOS_DEPS:-$ROOT/ios-deps}/arm64"
WORK="${OBS_IOS_WORK:-$ROOT/ios-deps/work}-extra"
MIN_IOS=17.0
JOBS="$(sysctl -n hw.ncpu)"

FREETYPE_TAG=VER-2-13-3

mkdir -p "$PREFIX/include" "$PREFIX/lib" "$WORK"

fetch() {
	local url="$1" ref="$2" dir="$WORK/$3"
	rm -rf "$dir"
	git clone --quiet --depth 1 --branch "$ref" "$url" "$dir"
}

cmake_install() {
	local source="$1"
	shift
	cmake -S "$source" -B "$source/build-ios" -G Ninja \
		-DCMAKE_SYSTEM_NAME=iOS \
		-DCMAKE_OSX_SYSROOT=iphoneos \
		-DCMAKE_OSX_ARCHITECTURES=arm64 \
		-DCMAKE_OSX_DEPLOYMENT_TARGET="$MIN_IOS" \
		-DCMAKE_BUILD_TYPE=Release \
		-DCMAKE_INSTALL_PREFIX="$PREFIX" \
		-DCMAKE_INSTALL_LIBDIR=lib \
		-DCMAKE_PREFIX_PATH="$PREFIX;$BASE" \
		-DCMAKE_FIND_ROOT_PATH="$PREFIX;$BASE" \
		-DCMAKE_POSITION_INDEPENDENT_CODE=ON \
		-DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
		-DBUILD_SHARED_LIBS=OFF \
		"$@"
	cmake --build "$source/build-ios" --parallel "$JOBS"
	cmake --install "$source/build-ios"
}

fetch https://github.com/freetype/freetype.git "$FREETYPE_TAG" freetype
cmake_install "$WORK/freetype" -DFT_DISABLE_ZLIB=ON -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_PNG=ON \
	-DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON
