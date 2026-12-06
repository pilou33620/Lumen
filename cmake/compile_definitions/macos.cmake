# macos specific compile definitions

add_compile_definitions(SUNSHINE_PLATFORM="macos")

if (NOT SUNSHINE_BUILD_HOMEBREW)
    # Bundle layout for macOS app builds
    set(SUNSHINE_ASSETS_DIR ".Lumax/Lumax.app/Contents/Resources/assets")
    set(SUNSHINE_ASSETS_DIR_DEF "../Resources/assets")
endif()

set(MACOS_LINK_DIRECTORIES
        /opt/homebrew/lib
        /opt/local/lib
        /usr/local/lib)

foreach(dir ${MACOS_LINK_DIRECTORIES})
    if(EXISTS ${dir})
        link_directories(${dir})
    endif()
endforeach()

if(NOT BOOST_USE_STATIC AND NOT FETCH_CONTENT_BOOST_USED)
    ADD_DEFINITIONS(-DBOOST_LOG_DYN_LINK)
endif()

# ScreenCaptureKit for system audio capture (macOS 12.3+)
FIND_LIBRARY(SCREEN_CAPTURE_KIT_LIBRARY ScreenCaptureKit)

list(APPEND SUNSHINE_EXTERNAL_LIBRARIES
        ${APP_KIT_LIBRARY}
        ${APP_SERVICES_LIBRARY}
        ${AUDIO_TOOLBOX_LIBRARY}
        ${AUDIO_UNIT_LIBRARY}
        ${AV_FOUNDATION_LIBRARY}
        ${CORE_AUDIO_LIBRARY}
        ${CORE_MEDIA_LIBRARY}
        ${CORE_VIDEO_LIBRARY}
        "-framework ServiceManagement"
        ${FOUNDATION_LIBRARY}
        ${IOKIT_LIBRARY}
        ${VIDEO_TOOLBOX_LIBRARY}
        "-framework IOSurface"
        ${SCREEN_CAPTURE_KIT_LIBRARY})

set(MACOS_APP_NAME "Lumax")
set(APPLE_PLIST_TEMPLATE "${SUNSHINE_SOURCE_ASSETS_DIR}/macos/build/Info.plist.in")
set(APPLE_PLIST_FILE "${CMAKE_BINARY_DIR}/Info.plist")
set(APPLE_ENTITLEMENTS_FILE "${SUNSHINE_SOURCE_ASSETS_DIR}/macos/entitlements.plist")
configure_file("${APPLE_PLIST_TEMPLATE}" "${APPLE_PLIST_FILE}" @ONLY)

set(PLATFORM_TARGET_FILES
        "${CMAKE_SOURCE_DIR}/src/platform/macos/av_audio.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/av_audio.mm"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/av_img_t.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/audio_consumer_gate.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/av_video.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/av_video.m"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/sc_capture.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/sc_capture.m"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/sc_audio.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/sc_audio.m"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/virtual_display.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/virtual_display.m"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/capture_guard.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/capture_guard.mm"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/display.mm"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/lock_capture.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/lock_capture.mm"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/lock_screen_protocol.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/input.cpp"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/gamepad.m"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/hid_gamepad.m"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/gamepad_bridge.mm"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/smooth_scroll.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/smooth_scroll.mm"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/permissions.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/permissions.mm"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/microphone.mm"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/misc.mm"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/misc.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/nv12_zero_device.cpp"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/nv12_zero_device.h"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/publish.cpp"
        "${CMAKE_SOURCE_DIR}/third-party/TPCircularBuffer/TPCircularBuffer.c"
        "${CMAKE_SOURCE_DIR}/third-party/TPCircularBuffer/TPCircularBuffer.h"
        ${APPLE_ENTITLEMENTS_FILE}
        ${APPLE_PLIST_FILE})

# virtual_display.m uses ARC (required for CGVirtualDisplay private API lifecycle management)
set_source_files_properties(
        "${CMAKE_SOURCE_DIR}/src/platform/macos/virtual_display.m"
        PROPERTIES COMPILE_FLAGS "-fobjc-arc")

# Build vd_helper: standalone subprocess for creating CGVirtualDisplay
add_executable(vd_helper "${CMAKE_SOURCE_DIR}/src/platform/macos/vd_helper.m")
set_source_files_properties(
        "${CMAKE_SOURCE_DIR}/src/platform/macos/vd_helper.m"
        PROPERTIES COMPILE_FLAGS "-fobjc-arc")
target_link_libraries(vd_helper PRIVATE
        "-framework Foundation"
        "-framework AppKit"
        "-framework CoreGraphics"
        "-F/System/Library/PrivateFrameworks"
        "-framework SkyLight")
# Place vd_helper next to the sunshine binary
set_target_properties(vd_helper PROPERTIES
        RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")

# Build lumen_lock_helper: root LaunchDaemon that captures the lock screen (MRC, like lock_capture.mm)
add_executable(lumen_lock_helper
        "${CMAKE_SOURCE_DIR}/src/platform/macos/lock_helper.mm"
        "${CMAKE_SOURCE_DIR}/src/platform/macos/lock_capture.mm")
target_include_directories(lumen_lock_helper PRIVATE "${CMAKE_SOURCE_DIR}")
# The only client the daemon accepts. A constant path: the daemon itself runs from a root-only copy.
if(SUNSHINE_BUILD_HOMEBREW)
    target_compile_definitions(lumen_lock_helper PRIVATE LUMEN_PEER_PATH="${CMAKE_INSTALL_PREFIX}/bin/lumen")
else()
    target_compile_definitions(lumen_lock_helper PRIVATE LUMEN_PEER_PATH="/Applications/${MACOS_APP_NAME}.app/Contents/MacOS/${MACOS_APP_NAME}")
endif()
target_link_libraries(lumen_lock_helper PRIVATE
        "-framework Foundation"
        "-framework CoreFoundation"
        "-framework CoreGraphics"
        "-framework CoreVideo"
        "-framework IOSurface"
        "-framework SystemConfiguration")
set_target_properties(lumen_lock_helper PROPERTIES
        RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
# An embedded Info.plist gives the bare daemon binary a bundle identifier: macOS keys screen capture
# approvals by it, and without one it asks again for every lock screen capture.
set(LUMEN_LOCK_HELPER_PLIST_FILE "${CMAKE_BINARY_DIR}/lock_helper_Info.plist")
configure_file("${SUNSHINE_SOURCE_ASSETS_DIR}/macos/build/lock_helper_Info.plist.in" "${LUMEN_LOCK_HELPER_PLIST_FILE}" @ONLY)
target_link_options(lumen_lock_helper PRIVATE LINKER:-sectcreate,__TEXT,__info_plist,${LUMEN_LOCK_HELPER_PLIST_FILE})
