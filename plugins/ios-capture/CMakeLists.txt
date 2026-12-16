cmake_minimum_required(VERSION 3.28...3.30)

add_library(ios-capture MODULE)
add_library(OBS::ios-capture ALIAS ios-capture)

target_sources(ios-capture PRIVATE ios-audio.m ios-broadcast.m ios-broadcast-protocol.h ios-browser.m ios-camera.m ios-capture.h ios-capture.m ios-compositor.m ios-screen.m)

target_compile_options(ios-capture PRIVATE -fobjc-arc -Wno-deprecated-declarations -Wno-format-nonliteral -Wno-format-security)

target_link_libraries(
  ios-capture
  PRIVATE
    OBS::libobs
    "$<LINK_LIBRARY:FRAMEWORK,Accelerate.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,AVFoundation.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,CoreGraphics.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,CoreMedia.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,CoreVideo.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,IOSurface.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,ReplayKit.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,Foundation.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,UIKit.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,WebKit.framework>"
)

set_target_properties_obs(ios-capture PROPERTIES FOLDER plugins PREFIX "")

set(OBS_BROADCAST_BUNDLE_ID "com.obsproject.studio.broadcast")

configure_file(
  "${CMAKE_CURRENT_SOURCE_DIR}/broadcast-extension/Info.plist.in"
  "${CMAKE_CURRENT_BINARY_DIR}/Info-broadcast.plist"
  @ONLY
)

add_executable(obs-broadcast MACOSX_BUNDLE broadcast-extension/SampleHandler.m ios-broadcast-protocol.h)

target_compile_options(obs-broadcast PRIVATE -fobjc-arc -fapplication-extension)

target_link_options(obs-broadcast PRIVATE -fapplication-extension -e _NSExtensionMain)

target_link_libraries(
  obs-broadcast
  PRIVATE
    "$<LINK_LIBRARY:FRAMEWORK,Accelerate.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,CoreMedia.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,CoreVideo.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,Foundation.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,ImageIO.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,IOSurface.framework>"
    "$<LINK_LIBRARY:FRAMEWORK,ReplayKit.framework>"
)

set_target_properties(
  obs-broadcast
  PROPERTIES
    FOLDER plugins
    OUTPUT_NAME OBSBroadcast
    MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_BINARY_DIR}/Info-broadcast.plist"
    XCODE_PRODUCT_TYPE "com.apple.product-type.app-extension"
    XCODE_ATTRIBUTE_WRAPPER_EXTENSION appex
    XCODE_ATTRIBUTE_PRODUCT_NAME OBSBroadcast
    XCODE_ATTRIBUTE_PRODUCT_BUNDLE_IDENTIFIER "${OBS_BROADCAST_BUNDLE_ID}"
    XCODE_ATTRIBUTE_TARGETED_DEVICE_FAMILY "1,2"
    XCODE_ATTRIBUTE_IPHONEOS_DEPLOYMENT_TARGET "${CMAKE_OSX_DEPLOYMENT_TARGET}"
    XCODE_ATTRIBUTE_SKIP_INSTALL YES
    XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED NO
    XCODE_ATTRIBUTE_CODE_SIGNING_REQUIRED NO
    XCODE_ATTRIBUTE_CODE_SIGN_IDENTITY ""
    XCODE_ATTRIBUTE_APPLICATION_EXTENSION_API_ONLY YES
    XCODE_ATTRIBUTE_CLANG_ENABLE_OBJC_ARC YES
)
