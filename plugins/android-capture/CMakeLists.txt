cmake_minimum_required(VERSION 3.28...3.30)

add_library(android-capture MODULE)
add_library(OBS::android-capture ALIAS android-capture)

target_sources(
  android-capture
  PRIVATE android-audio.c android-browser.c android-camera.c android-capture.c android-capture.h android-encoder.c android-jni.c android-screen.c
)

target_link_libraries(android-capture PRIVATE OBS::libobs EGL GLESv3 aaudio android camera2ndk log mediandk)

set_target_properties_obs(android-capture PROPERTIES FOLDER plugins PREFIX "")
