target_link_libraries(
  libobs
  PRIVATE
    "$<LINK_LIBRARY:FRAMEWORK,AudioToolbox.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,CoreAudio.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,CoreFoundation.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,Foundation.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,UIKit.framework>"
)

target_sources(
  libobs
  PRIVATE
    audio-monitoring/ios/coreaudio-output.c
    obs-ios.m
    util/apple/cfstring-utils.h
    util/pipe-ios.c
    util/platform-cocoa.m
    util/platform-nix.c
    util/threading-posix.c
    util/threading-posix.h
)

target_compile_options(libobs PUBLIC "$<$<NOT:$<COMPILE_LANGUAGE:Swift>>:-Wno-strict-prototypes;-Wno-shorten-64-to-32>")

set_property(SOURCE obs-ios.m util/platform-cocoa.m obs-core-modules-loader-ios.m PROPERTY COMPILE_OPTIONS -fobjc-arc)
set_target_properties(libobs PROPERTIES OUTPUT_NAME obs)
