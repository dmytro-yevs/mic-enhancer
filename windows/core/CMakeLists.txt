# mic_enhancer_core.dll: the shared voice chain (engine/), the lock-free helpers shared with the
# macOS app (app/Sources/Audio) and the Windows audio layer. x64, MSVC. Built by build.ps1.
cmake_minimum_required(VERSION 3.20)
project(mic_enhancer_core LANGUAGES C CXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>") # no VC++ redistributable

set(REPO "${CMAKE_CURRENT_SOURCE_DIR}/../..")
set(SHARED "${REPO}/app/Sources/Audio")
set(DF_LIB "${REPO}/vendor/DeepFilterNet/target/x86_64-pc-windows-msvc/release/df.lib")
if(NOT EXISTS "${DF_LIB}")
  message(FATAL_ERROR "Missing ${DF_LIB}. Run windows/scripts/bootstrap.ps1 first.")
endif()

add_library(mic_enhancer_core SHARED
  "${REPO}/engine/src/voice_chain.cpp"
  "${SHARED}/SPSCRing.c" "${SHARED}/MeterHistory.c" "${SHARED}/TakeRecorder.c"
  endpoints.cpp watcher.cpp pipeline.cpp take_player.cpp core.def)
target_include_directories(mic_enhancer_core PRIVATE "${REPO}/engine/include" "${SHARED}" .)
target_compile_definitions(mic_enhancer_core PRIVATE _USE_MATH_DEFINES NOMINMAX UNICODE _UNICODE)
target_compile_options(mic_enhancer_core PRIVATE /W3 /utf-8)
set_source_files_properties("${SHARED}/SPSCRing.c" PROPERTIES COMPILE_OPTIONS "/std:c11;/experimental:c11atomics")
# These two use the GCC atomic builtins, which MSVC does not have.
set_source_files_properties("${SHARED}/MeterHistory.c" "${SHARED}/TakeRecorder.c" PROPERTIES
  COMPILE_OPTIONS "/volatile:ms;/wd4114;/FI${CMAKE_CURRENT_SOURCE_DIR}/gcc_atomics.h")
target_link_libraries(mic_enhancer_core PRIVATE "${DF_LIB}"
  ole32 uuid avrt cfgmgr32 propsys advapi32 ws2_32 userenv ntdll bcrypt synchronization)
