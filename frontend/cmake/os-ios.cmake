target_sources(
  obs-studio
  PRIVATE
    utility/CrashHandler_Linux.cpp
    utility/IOSBackground.hpp
    utility/IOSBackground.mm
    utility/NativeEventFilter.cpp
    utility/platform-ios.mm
    utility/system-info-macos.mm
)

target_compile_options(obs-studio PRIVATE -Wno-quoted-include-in-framework-header -Wno-comma)

set_property(
  SOURCE utility/platform-ios.mm utility/system-info-macos.mm utility/IOSBackground.mm
  APPEND
  PROPERTY COMPILE_OPTIONS -fobjc-arc -fmodules -fcxx-modules
)

target_link_libraries(
  obs-studio
  PRIVATE
    "$<LINK_LIBRARY:FRAMEWORK,UIKit.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,Foundation.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,AVFoundation.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,BackgroundTasks.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,PhotosUI.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,UniformTypeIdentifiers.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,CoreGraphics.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,QuartzCore.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,Metal.framework>"
)

find_package(Qt6 REQUIRED Core Gui Widgets Svg Network)
target_link_options(
  obs-studio
  PRIVATE
    -Wl,-export_dynamic
    "LINKER:-force_load,$<TARGET_FILE:Qt6::Core>"
    "LINKER:-force_load,$<TARGET_FILE:Qt6::Gui>"
    "LINKER:-force_load,$<TARGET_FILE:Qt6::Widgets>"
    "LINKER:-force_load,$<TARGET_FILE:Qt6::Svg>"
    "LINKER:-force_load,$<TARGET_FILE:Qt6::Network>"
)

set(OBS_IOS_BUNDLE_ID "com.obsproject.studio" CACHE STRING "iOS bundle identifier")
set(OBS_IOS_PLIST_TEMPLATE "${CMAKE_CURRENT_SOURCE_DIR}/cmake/templates/Info-ios.plist.in")
set(OBS_IOS_PLIST "${CMAKE_CURRENT_BINARY_DIR}/Info-ios.plist")

set(MACOSX_BUNDLE_EXECUTABLE_NAME "OBSStudio")
set(MACOSX_BUNDLE_GUI_IDENTIFIER "${OBS_IOS_BUNDLE_ID}")
set(MACOSX_BUNDLE_SHORT_VERSION_STRING "${OBS_VERSION_CANONICAL}")
set(MACOSX_BUNDLE_BUNDLE_VERSION "${OBS_BUILD_NUMBER}")
configure_file("${OBS_IOS_PLIST_TEMPLATE}" "${OBS_IOS_PLIST}" @ONLY)

set_target_properties(
  obs-studio
  PROPERTIES
    MACOSX_BUNDLE TRUE
    MACOSX_BUNDLE_INFO_PLIST "${OBS_IOS_PLIST}"
    OUTPUT_NAME "OBSStudio"
    XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "${OBS_IOS_BUNDLE_ID}"
    XCODE_ATTRIBUTE_PRODUCT_NAME "OBSStudio"
    XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
    XCODE_ATTRIBUTE_IPHONEOS_DEPLOYMENT_TARGET "${CMAKE_OSX_DEPLOYMENT_TARGET}"
    XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED NO
    XCODE_ATTRIBUTE_CODE_SIGNING_REQUIRED NO
    XCODE_ATTRIBUTE_CODE_SIGN_IDENTITY ""
    XCODE_ATTRIBUTE_ENABLE_BITCODE NO
    XCODE_ATTRIBUTE_LD_RUNPATH_SEARCH_PATHS "@executable_path/Frameworks"
    XCODE_ATTRIBUTE_OTHER_LDFLAGS "-Wl,-rpath,@executable_path/Frameworks"
)

if(TARGET obs-broadcast)
  add_dependencies(obs-studio obs-broadcast)
  set_property(TARGET obs-studio PROPERTY XCODE_EMBED_APP_EXTENSIONS obs-broadcast)
  set_property(TARGET obs-studio PROPERTY XCODE_EMBED_APP_EXTENSIONS_CODE_SIGN_ON_COPY OFF)
endif()

install(TARGETS obs-studio BUNDLE DESTINATION . COMPONENT Runtime)
