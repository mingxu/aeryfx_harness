add_executable(AeryFXHarness WIN32 Harness.cpp
  "${VST3_SDK}/public.sdk/source/vst/hosting/module_win32.cpp"
  "${VST3_SDK}/public.sdk/source/vst/hosting/plugprovider.cpp")
target_compile_features(AeryFXHarness PRIVATE cxx_std_20)
if(MSVC)
  set_source_files_properties("${VST3_SDK}/public.sdk/source/vst/hosting/module_win32.cpp"
    PROPERTIES COMPILE_OPTIONS /Zc:char8_t-)
endif()
target_compile_definitions(AeryFXHarness PRIVATE
  NOMINMAX UNICODE _UNICODE WINVER=0x0A00 _WIN32_WINNT=0x0A00 NTDDI_VERSION=0x0A000003)
if(MINGW)
  target_link_options(AeryFXHarness PRIVATE -municode)
endif()
target_link_libraries(AeryFXHarness PRIVATE sdk_hosting advapi32 comdlg32 shell32 winmm dwmapi uxtheme)
