cmake_minimum_required(VERSION 3.20)
project(voicechain LANGUAGES C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()
if(NOT CMAKE_OSX_ARCHITECTURES)
  set(CMAKE_OSX_ARCHITECTURES arm64)
endif()
if(NOT CMAKE_OSX_DEPLOYMENT_TARGET)
  set(CMAKE_OSX_DEPLOYMENT_TARGET 14.0)
endif()

set(DF_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../vendor/DeepFilterNet" CACHE PATH "DeepFilterNet checkout")
set(DF_LIB "${DF_ROOT}/target/release/libdf.a")
set(DF_MODEL "${DF_ROOT}/models/DeepFilterNet3_onnx.tar.gz")
if(NOT EXISTS "${DF_LIB}")
  message(FATAL_ERROR "Missing ${DF_LIB}. Build it with:\n"
    "  (cd ${DF_ROOT} && cargo build --release -p deep_filter --no-default-features --features capi --lib)")
endif()

# Output both artifacts directly into the build directory (engine/build/libvoicechain.a).
set(CMAKE_ARCHIVE_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")
set(CMAKE_RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}")

add_library(voicechain STATIC src/voice_chain.cpp)
target_include_directories(voicechain PUBLIC include)
target_compile_options(voicechain PRIVATE -Wall -Wextra -O3)

# Linked by full path (target/release also holds libdf.dylib). rustc --print native-static-libs
# reports "-lSystem -lc -lm", all part of libSystem, which the linker adds by default; trial
# linking confirms nothing else is needed. Keep in sync with Engine.xcconfig.
add_library(deepfilter STATIC IMPORTED)
set_target_properties(deepfilter PROPERTIES IMPORTED_LOCATION "${DF_LIB}")
target_link_libraries(voicechain PUBLIC deepfilter)

add_executable(voicechain-cli cli/main.cpp)
target_compile_options(voicechain-cli PRIVATE -Wall -Wextra)
target_compile_definitions(voicechain-cli PRIVATE VC_DEFAULT_MODEL_PATH="${DF_MODEL}")
target_link_libraries(voicechain-cli PRIVATE voicechain)
