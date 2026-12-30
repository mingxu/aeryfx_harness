cmake_minimum_required(VERSION 3.21)
project(PluginHarness VERSION 1.0.0 LANGUAGES C CXX)

set(VST3_SDK "" CACHE PATH "Steinberg VST3 SDK root with initialized submodules")
if(NOT EXISTS "${VST3_SDK}/CMakeLists.txt" OR
   NOT EXISTS "${VST3_SDK}/public.sdk/source/vst/hosting/plugprovider.cpp")
  message(FATAL_ERROR "Set VST3_SDK to a Steinberg VST3 SDK checkout with initialized submodules.")
endif()

if(APPLE)
  enable_language(OBJCXX)
elseif(NOT WIN32)
  message(FATAL_ERROR "Plugin Harness supports macOS and Windows.")
endif()

set(SMTG_ENABLE_VSTGUI_SUPPORT OFF)
set(SMTG_ENABLE_VST3_PLUGIN_EXAMPLES OFF)
set(SMTG_ENABLE_VST3_HOSTING_EXAMPLES OFF)
add_subdirectory("${VST3_SDK}" vst3-sdk EXCLUDE_FROM_ALL)

if(WIN32)
  add_subdirectory(src/windows)
  set_target_properties(AeryFXHarness PROPERTIES RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/out")
  return()
endif()

set(PLUGIN_HARNESS_STATE_SUBDIR "sounds/plugin_harness" CACHE STRING
  "Default token and recording directory relative to the current user's home")
set(PLUGIN_HARNESS_BUNDLE_ID "org.pluginharness.AudioUnitHarness" CACHE STRING "macOS app bundle identifier")

add_executable(au-harness MACOSX_BUNDLE
  src/App.mm src/OfflineRender.mm src/LiveAudio.mm src/MCPServer.mm
  src/EditorAutomation.mm src/EditorRecorder.mm src/VST3Host.mm
  "${VST3_SDK}/public.sdk/source/vst/hosting/module_mac.mm"
  "${VST3_SDK}/public.sdk/source/vst/hosting/plugprovider.cpp"
  "${VST3_SDK}/public.sdk/source/common/memorystream.cpp")
set_target_properties(au-harness PROPERTIES
  OUTPUT_NAME "Audio Unit Harness"
  CXX_STANDARD 17 CXX_STANDARD_REQUIRED ON
  MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_SOURCE_DIR}/resources/Harness-Info.plist.in"
  MACOSX_BUNDLE_GUI_IDENTIFIER "${PLUGIN_HARNESS_BUNDLE_ID}"
  MACOSX_BUNDLE_BUNDLE_NAME "Audio Unit Harness"
  MACOSX_BUNDLE_BUNDLE_VERSION "${PROJECT_VERSION}"
  MACOSX_BUNDLE_SHORT_VERSION_STRING "${PROJECT_VERSION}")
target_compile_definitions(au-harness PRIVATE HARNESS_VST3=1
  PLUGIN_HARNESS_STATE_SUBDIR="${PLUGIN_HARNESS_STATE_SUBDIR}")
target_link_libraries(au-harness PRIVATE sdk_hosting
  "-framework AppKit" "-framework AudioToolbox" "-framework AVFoundation"
  "-framework CoreAudioKit" "-framework CoreGraphics" "-framework ScreenCaptureKit"
  "-framework CoreMedia" "-framework CoreVideo" "-framework UniformTypeIdentifiers")

if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  foreach(target IN ITEMS base sdk_common sdk_hosting au-harness)
    target_compile_definitions(${target} PRIVATE NDEBUG)
  endforeach()
endif()

set(vst3_license "${VST3_SDK}/LICENSE.txt")
set_source_files_properties("${vst3_license}" PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
target_sources(au-harness PRIVATE "${vst3_license}")

add_executable(au-render src/RenderCLI.mm src/OfflineRender.mm)
target_link_libraries(au-render PRIVATE "-framework Foundation" "-framework AudioToolbox" "-framework AVFoundation")
foreach(target IN ITEMS au-harness au-render)
  target_compile_options(${target} PRIVATE -fobjc-arc)
  set_target_properties(${target} PROPERTIES OBJCXX_STANDARD 17 OBJCXX_STANDARD_REQUIRED ON
    RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/out")
endforeach()

if(NOT CMAKE_GENERATOR STREQUAL "Xcode")
  add_custom_command(TARGET au-harness POST_BUILD
    COMMAND /usr/bin/codesign --force --sign - "$<TARGET_BUNDLE_DIR:au-harness>"
    COMMENT "Ad-hoc signing Audio Unit Harness" VERBATIM)
endif()
