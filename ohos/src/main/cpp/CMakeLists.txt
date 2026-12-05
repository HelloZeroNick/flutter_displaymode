# HarmonyOS 构建脚本（flutter_displaymode 的 FFI 半身）。
#
# hvigor 通过 ohos/build-profile.json5 的
#   buildOption.externalNativeOptions.path
# 调起本文件，产物 libdisplay_mode.so 打进 HAR，再合并进依赖它的 HAP 的 libs/<abi>/。
# Dart 侧用 DynamicLibrary.open('libdisplay_mode.so') 直接加载，不需要 NAPI/ArkTS。
cmake_minimum_required(VERSION 3.5.0)
project(display_mode)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)

add_library(display_mode SHARED display_mode.c)

# 默认隐藏，只有标了 FFI_PLUGIN_EXPORT 的函数对外可见。
target_compile_options(display_mode PRIVATE -fvisibility=hidden -Wall -Wextra)

target_link_libraries(display_mode PUBLIC
    libnative_vsync.so            # OH_NativeVSync_*
    libnative_display_manager.so  # OH_NativeDisplayManager_GetDefaultDisplay*
    libhilog_ndk.z.so)            # OH_LOG_*
