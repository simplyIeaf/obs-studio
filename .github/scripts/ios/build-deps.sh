#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
PREFIX="${OBS_IOS_DEPS:-$ROOT/ios-deps}/arm64"
WORK="${OBS_IOS_WORK:-$ROOT/ios-deps/work}"
MIN_IOS=17.0
SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
JOBS="$(sysctl -n hw.ncpu)"

FFMPEG_TAG=n8.0
X264_REF=stable
JANSSON_TAG=v2.14
CURL_TAG=curl-8_15_0
MBEDTLS_TAG=mbedtls-3.6.4
JSON_TAG=v3.11.3
SIMDE_TAG=v0.8.2
UTHASH_TAG=v2.3.0

mkdir -p "$PREFIX/include" "$PREFIX/lib" "$WORK"

fetch() {
	local url="$1" ref="$2" dir="$WORK/$3"
	rm -rf "$dir"
	git clone --quiet --depth 1 --recurse-submodules --shallow-submodules --branch "$ref" "$url" "$dir"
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
		-DCMAKE_PREFIX_PATH="$PREFIX" \
		-DCMAKE_FIND_ROOT_PATH="$PREFIX" \
		-DCMAKE_POSITION_INDEPENDENT_CODE=ON \
		-DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
		-DBUILD_SHARED_LIBS=OFF \
		"$@"
	cmake --build "$source/build-ios" --parallel "$JOBS"
	cmake --install "$source/build-ios"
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
	-DCURL_CA_PATH=none -DUSE_APPLE_SECTRUST=OFF

CC_IOS="$(xcrun --sdk iphoneos --find clang) -arch arm64 -isysroot $SDK -miphoneos-version-min=$MIN_IOS"
CXX_IOS="$(xcrun --sdk iphoneos --find clang++) -arch arm64 -isysroot $SDK -miphoneos-version-min=$MIN_IOS"

fetch https://github.com/mirror/x264.git "$X264_REF" x264
(
	cd "$WORK/x264"
	export AS="$CC_IOS"
	./configure --prefix="$PREFIX" --host=aarch64-apple-darwin --enable-static --enable-pic --disable-cli \
		--extra-cflags="-arch arm64 -isysroot $SDK -miphoneos-version-min=$MIN_IOS" \
		--extra-ldflags="-arch arm64 -isysroot $SDK -miphoneos-version-min=$MIN_IOS" \
		--sysroot="$SDK" || { tail -n 50 config.log >&2; exit 1; }
	make -j"$JOBS"
	make install
)

fetch https://github.com/FFmpeg/FFmpeg.git "$FFMPEG_TAG" ffmpeg
(
	cd "$WORK/ffmpeg"
	./configure --prefix="$PREFIX" --target-os=darwin --arch=arm64 --enable-cross-compile \
		--cc="$CC_IOS" --cxx="$CXX_IOS" --enable-pic --enable-shared --disable-static \
		--disable-programs --disable-doc --disable-autodetect --disable-vulkan \
		--enable-zlib --enable-videotoolbox --enable-audiotoolbox \
		--install-name-dir=@rpath || { tail -n 50 ffbuild/config.log >&2; exit 1; }
	make -j"$JOBS"
	make install
)

echo "iOS dependencies installed in $PREFIX"
