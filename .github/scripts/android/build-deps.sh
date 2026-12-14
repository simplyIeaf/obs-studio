#!/usr/bin/env bash
set -euo pipefail

ABI="${1:?usage: build-deps.sh <arm64-v8a|armeabi-v7a|x86_64|x86>}"
: "${ANDROID_NDK_HOME:?ANDROID_NDK_HOME is not set}"

API=29
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
PREFIX="${OBS_ANDROID_DEPS:-$ROOT/android-deps}/$ABI"
WORK="${OBS_ANDROID_WORK:-$ROOT/android-deps/work}/$ABI"
TOOLCHAIN="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64"
JOBS="$(nproc)"

FFMPEG_TAG=n8.0
X264_REF=stable
JANSSON_TAG=v2.14
CURL_TAG=curl-8_15_0
MBEDTLS_TAG=mbedtls-3.6.4
JSON_TAG=v3.11.3
SIMDE_TAG=v0.8.2
UTHASH_TAG=v2.3.0

case "$ABI" in
arm64-v8a)
	TRIPLE=aarch64-linux-android
	CLANG=aarch64-linux-android$API
	FF_ARGS=(--arch=aarch64 --cpu=armv8-a)
	X264_HOST=aarch64-linux
	X264_ARGS=()
	;;
armeabi-v7a)
	TRIPLE=arm-linux-androideabi
	CLANG=armv7a-linux-androideabi$API
	FF_ARGS=(--arch=arm --cpu=armv7-a --enable-neon)
	X264_HOST=arm-linux
	X264_ARGS=()
	;;
x86_64)
	TRIPLE=x86_64-linux-android
	CLANG=x86_64-linux-android$API
	FF_ARGS=(--arch=x86_64)
	X264_HOST=x86_64-linux
	X264_ARGS=()
	;;
x86)
	TRIPLE=i686-linux-android
	CLANG=i686-linux-android$API
	FF_ARGS=(--arch=x86 --cpu=i686 --disable-asm)
	X264_HOST=i686-linux
	X264_ARGS=(--disable-asm)
	;;
*)
	echo "unsupported ABI: $ABI" >&2
	exit 1
	;;
esac

mkdir -p "$PREFIX/include" "$PREFIX/lib" "$WORK"

fetch() {
	local url="$1" ref="$2" dir="$WORK/$3"
	rm -rf "$dir"
	git clone --quiet --depth 1 --recurse-submodules --shallow-submodules --branch "$ref" "$url" "$dir"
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
		-DCMAKE_PREFIX_PATH="$PREFIX" \
		-DCMAKE_FIND_ROOT_PATH="$PREFIX" \
		-DCMAKE_POSITION_INDEPENDENT_CODE=ON \
		-DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
		-DBUILD_SHARED_LIBS=OFF \
		"$@"
	cmake --build "$source/build-android" --parallel "$JOBS"
	cmake --install "$source/build-android"
}

fetch https://github.com/simd-everywhere/simde.git "$SIMDE_TAG" simde
rm -rf "$PREFIX/include/simde"
cp -r "$WORK/simde/simde" "$PREFIX/include/simde"

fetch https://github.com/troydhanson/uthash.git "$UTHASH_TAG" uthash
cp "$WORK/uthash/src/"*.h "$PREFIX/include/"

fetch https://github.com/nlohmann/json.git "$JSON_TAG" json
cmake_install "$WORK/json" -DJSON_BuildTests=OFF

fetch https://github.com/akheron/jansson.git "$JANSSON_TAG" jansson
cmake_install "$WORK/jansson" -DJANSSON_BUILD_DOCS=OFF -DJANSSON_EXAMPLES=OFF -DJANSSON_WITHOUT_TESTS=ON \
	-DJANSSON_BUILD_SHARED_LIBS=OFF

fetch https://github.com/Mbed-TLS/mbedtls.git "$MBEDTLS_TAG" mbedtls
cmake_install "$WORK/mbedtls" -DENABLE_PROGRAMS=OFF -DENABLE_TESTING=OFF

fetch https://github.com/curl/curl.git "$CURL_TAG" curl
cmake_install "$WORK/curl" -DCURL_USE_MBEDTLS=ON -DCURL_USE_OPENSSL=OFF -DCURL_USE_LIBPSL=OFF \
	-DCURL_USE_LIBSSH2=OFF -DUSE_NGHTTP2=OFF -DUSE_LIBIDN2=OFF -DCURL_BROTLI=OFF -DCURL_ZSTD=OFF \
	-DCURL_ZLIB=ON -DHTTP_ONLY=ON -DBUILD_CURL_EXE=OFF -DBUILD_TESTING=OFF -DCURL_CA_BUNDLE=none \
	-DCURL_CA_PATH=/system/etc/security/cacerts

export CC="$TOOLCHAIN/bin/$CLANG-clang"
export CXX="$TOOLCHAIN/bin/$CLANG-clang++"
export AR="$TOOLCHAIN/bin/llvm-ar"
export RANLIB="$TOOLCHAIN/bin/llvm-ranlib"
export STRIP="$TOOLCHAIN/bin/llvm-strip"
export NM="$TOOLCHAIN/bin/llvm-nm"

fetch https://github.com/mirror/x264.git "$X264_REF" x264
(
	cd "$WORK/x264"
	./configure --prefix="$PREFIX" --host="$X264_HOST" --sysroot="$TOOLCHAIN/sysroot" \
		--enable-static --enable-pic --disable-cli "${X264_ARGS[@]}"
	make -j"$JOBS"
	make install
)

fetch https://github.com/FFmpeg/FFmpeg.git "$FFMPEG_TAG" ffmpeg
(
	cd "$WORK/ffmpeg"
	./configure --prefix="$PREFIX" --target-os=android --enable-cross-compile \
		--sysroot="$TOOLCHAIN/sysroot" --cc="$CC" --cxx="$CXX" --ar="$AR" --ranlib="$RANLIB" \
		--strip="$STRIP" --nm="$NM" --enable-pic --enable-shared --disable-static --disable-programs \
		--disable-doc --disable-vulkan --enable-zlib --extra-ldflags="-Wl,-z,max-page-size=16384" \
		"${FF_ARGS[@]}"
	make -j"$JOBS"
	make install
)

echo "dependencies for $ABI ($TRIPLE) installed in $PREFIX"
