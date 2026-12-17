target_sources(
  obs-studio
  PRIVATE
    utility/AndroidSurface.cpp
    utility/AndroidSurface.hpp
    utility/CrashHandler_Linux.cpp
    utility/NativeEventFilter.cpp
    utility/platform-android.cpp
    utility/system-info-android.cpp
)

target_link_libraries(obs-studio PRIVATE android log)

set(OBS_ANDROID_PACKAGE_DIR "${CMAKE_SOURCE_DIR}/frontend/android" CACHE PATH "Android package source directory")

set(_obs_android_version_code 1)
if(DEFINED ENV{GITHUB_RUN_NUMBER} AND "$ENV{GITHUB_RUN_NUMBER}" MATCHES "^[0-9]+$")
  set(_obs_android_version_code "$ENV{GITHUB_RUN_NUMBER}")
endif()

set_target_properties(
  obs-studio
  PROPERTIES
    QT_ANDROID_PACKAGE_SOURCE_DIR "${OBS_ANDROID_PACKAGE_DIR}"
    QT_ANDROID_PACKAGE_NAME "com.obsproject.studio"
    QT_ANDROID_MIN_SDK_VERSION 29
    QT_ANDROID_TARGET_SDK_VERSION 34
    QT_ANDROID_VERSION_NAME "${OBS_VERSION_CANONICAL}"
    QT_ANDROID_VERSION_CODE ${_obs_android_version_code}
)
