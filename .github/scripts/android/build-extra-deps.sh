#!/usr/bin/env bash
set -euo pipefail

ABI="${1:?usage: build-extra-deps.sh <arm64-v8a|armeabi-v7a|x86_64|x86>}"
: "${ANDROID_NDK_HOME:?ANDROID_NDK_HOME is not set}"

API=29
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
PREFIX="${OBS_ANDROID_EXTRA_DEPS:-$ROOT/android-deps-extra}/$ABI"
BASE="${OBS_ANDROID_DEPS:-$ROOT/android-deps}/$ABI"
WORK="${OBS_ANDROID_WORK:-$ROOT/android-deps/work}-extra/$ABI"
JOBS="$(nproc)"

FREETYPE_TAG=VER-2-13-3
ASIO_TAG=asio-1-30-2
WEBSOCKETPP_TAG=0.8.2
QRCODEGEN_TAG=v1.8.0

mkdir -p "$PREFIX/include" "$PREFIX/lib" "$WORK"

fetch() {
	local url="$1" ref="$2" dir="$WORK/$3"
	rm -rf "$dir"
	git clone --quiet --depth 1 --branch "$ref" "$url" "$dir"
}

cmake_install() {
	local source="$1"
	shift
	cmake -S "$source" -B "$source/build-android" -G Ninja \
		-DCMAKE_TOOLCHAIN_FILE="$ANDROID_NDK_HOME/build/cmake/android.toolchain.cmake" \
		-DANDROID_ABI="$ABI" \
		-DANDROID_PLATFORM="android-$API" \
		-DANDROID_STL=c++_shared \
		-DCMAKE_BUILD_TYPE=Release \
		-DCMAKE_INSTALL_PREFIX="$PREFIX" \
		-DCMAKE_INSTALL_LIBDIR=lib \
		-DCMAKE_PREFIX_PATH="$PREFIX;$BASE" \
		-DCMAKE_FIND_ROOT_PATH="$PREFIX;$BASE" \
		-DCMAKE_POSITION_INDEPENDENT_CODE=ON \
		-DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
		-DBUILD_SHARED_LIBS=OFF \
		"$@"
	cmake --build "$source/build-android" --parallel "$JOBS"
	cmake --install "$source/build-android"
}

fetch https://github.com/freetype/freetype.git "$FREETYPE_TAG" freetype
cmake_install "$WORK/freetype" -DFT_DISABLE_ZLIB=ON -DFT_DISABLE_BZIP2=ON -DFT_DISABLE_PNG=ON \
	-DFT_DISABLE_HARFBUZZ=ON -DFT_DISABLE_BROTLI=ON

fetch https://github.com/chriskohlhoff/asio.git "$ASIO_TAG" asio
rm -rf "$PREFIX/include/asio" "$PREFIX/include/asio.hpp"
cp -r "$WORK/asio/asio/include/asio" "$PREFIX/include/asio"
cp "$WORK/asio/asio/include/asio.hpp" "$PREFIX/include/asio.hpp"

fetch https://github.com/zaphoyd/websocketpp.git "$WEBSOCKETPP_TAG" websocketpp
rm -rf "$PREFIX/include/websocketpp"
cp -r "$WORK/websocketpp/websocketpp" "$PREFIX/include/websocketpp"

fetch https://github.com/nayuki/QR-Code-generator.git "$QRCODEGEN_TAG" qrcodegen
mkdir -p "$PREFIX/include/qrcodegencpp"
cp "$WORK/qrcodegen/cpp/qrcodegen.hpp" "$PREFIX/include/qrcodegencpp/qrcodegen.hpp"
CXX="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/clang++"
TARGET="$(case "$ABI" in
arm64-v8a) echo aarch64-linux-android ;;
armeabi-v7a) echo armv7a-linux-androideabi ;;
x86_64) echo x86_64-linux-android ;;
x86) echo i686-linux-android ;;
esac)"
"$CXX" --target="$TARGET$API" -std=c++17 -O2 -fPIC -c "$WORK/qrcodegen/cpp/qrcodegen.cpp" -o "$WORK/qrcodegen.o"
"$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-ar" rcs "$PREFIX/lib/libqrcodegencpp.a" "$WORK/qrcodegen.o"
