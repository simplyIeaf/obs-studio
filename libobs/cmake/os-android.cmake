target_sources(
  libobs
  PRIVATE
    audio-monitoring/android/aaudio-output.c
    obs-android.c
    obs-android.h
    obs-nix-platform.c
    obs-nix-platform.h
    util/pipe-posix.c
    util/platform-nix.c
    util/threading-posix.c
    util/threading-posix.h
)

target_link_libraries(libobs PRIVATE android aaudio log m ${CMAKE_DL_LIBS})

set_target_properties(libobs PROPERTIES OUTPUT_NAME obs)
