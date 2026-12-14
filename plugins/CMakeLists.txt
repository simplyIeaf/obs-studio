cmake_minimum_required(VERSION 3.28...3.30)

if(NOT TARGET libobs)
  message(FATAL_ERROR "OBS Core modules require 'libobs' target.")
endif()

option(ENABLE_CORE_MODULES "Enable building OBS Core Modules" ON)
set_property(GLOBAL PROPERTY ENABLE_PLUGINS ${ENABLE_CORE_MODULES})

# FIXME: Remove with OBS 34.0.0
if(DEFINED ENABLE_PLUGINS)
  message(DEPRECATION "The ENABLE_PLUGINS cache variable is deprecated, use 'ENABLE_CORE_MODULES' instead")
  set(ENABLE_CORE_MODULES ${ENABLE_PLUGINS})
endif()

if(NOT ENABLE_CORE_MODULES)
  set_property(GLOBAL APPEND PROPERTY OBS_FEATURES_DISABLED "Core Modules")
  set_obs_core_modules()
  return()
endif()

set_property(GLOBAL APPEND PROPERTY OBS_FEATURES_ENABLED "Core Modules")

macro(check_obs_browser)
  if((OS_WINDOWS AND CMAKE_VS_PLATFORM_NAME MATCHES "(ARM64|x64)") OR OS_MACOS OR OS_LINUX)
    if(NOT EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/obs-browser/CMakeLists.txt")
      message(FATAL_ERROR "Required submodule 'obs-browser' not available.")
    else()
      add_core_module(obs-browser)
    endif()
  else()
    add_custom_target(obs-browser)
    target_disable(obs-browser)
  endif()
endmacro()

macro(check_obs_websocket)
  if(OS_IOS)
    add_custom_target(obs-websocket)
    target_disable(obs-websocket)
  elseif(NOT EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/obs-websocket/CMakeLists.txt")
    message(FATAL_ERROR "Required submodule 'obs-websocket' not available.")
  else()
    add_core_module(obs-websocket)
  endif()
endmacro()

# Add plugins in alphabetical order to retain order in IDE projects
add_core_module(android-capture PLATFORMS ANDROID)
add_core_module(image-source)
add_core_module(ios-capture PLATFORMS IOS)
add_core_module(mac-videotoolbox PLATFORMS MACOS IOS)

check_obs_browser()

add_core_module(obs-ffmpeg)
add_core_module(obs-filters)
add_core_module(obs-outputs)
add_core_module(obs-transitions)

check_obs_websocket()

add_core_module(obs-x264)
add_core_module(rtmp-services)
add_core_module(text-freetype2 PLATFORMS WINDOWS MACOS LINUX FREEBSD OPENBSD ANDROID IOS)
add_core_module(vlc-video PLATFORMS WINDOWS MACOS LINUX FREEBSD OPENBSD WITH_MESSAGE)

set_obs_core_modules()
