cmake_minimum_required(VERSION 3.20)

# Before project(): it creates empty cache entries that a later
# set(... CACHE ...) would not override.
set(CMAKE_OSX_DEPLOYMENT_TARGET "14.0")
set(CMAKE_OSX_ARCHITECTURES "arm64")

project(MicEnhancerDriver CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_POSITION_INDEPENDENT_CODE ON)
if(NOT CMAKE_BUILD_TYPE)
  set(CMAKE_BUILD_TYPE Release)
endif()

option(MICENHANCER_TRACE "Log libASPL operations to syslog" OFF)
set(CODESIGN_ID "-" CACHE STRING "Code signing identity ('-' = ad-hoc)")

set(DRIVER_NAME "MicEnhancer")
set(DRIVER_VERSION "0.1.0" CACHE STRING "Driver bundle version (the release build passes VERSION)")
set(DRIVER_IDENTIFIER "dev.micenhancer.driver")
set(DRIVER_FACTORY_UUID "BB006DB4-8C47-4B94-A0E6-0D343444B9D5")

# libASPL, compiled from the vendored sources (generated *.g.cpp files are
# committed upstream, so no code generation step is needed).
set(LIBASPL_DIR "${CMAKE_CURRENT_SOURCE_DIR}/../vendor/libASPL")
if(NOT EXISTS "${LIBASPL_DIR}/include/aspl/Driver.hpp")
  message(FATAL_ERROR "libASPL not found in ${LIBASPL_DIR}; run scripts/bootstrap.sh")
endif()
file(GLOB LIBASPL_SOURCES "${LIBASPL_DIR}/src/*.cpp")
add_library(aspl STATIC ${LIBASPL_SOURCES})
target_include_directories(aspl SYSTEM PUBLIC "${LIBASPL_DIR}/include")
target_compile_options(aspl PRIVATE -w)
target_link_libraries(aspl PUBLIC "-framework CoreFoundation")

# The plug-in: a Mach-O bundle packed as MicEnhancer.driver.
add_library(${DRIVER_NAME} MODULE src/Driver.cpp src/LoopbackRing.hpp)
target_compile_options(${DRIVER_NAME} PRIVATE -Wall -Wextra)
target_link_libraries(${DRIVER_NAME} PRIVATE aspl "-framework CoreAudio")
if(MICENHANCER_TRACE)
  target_compile_definitions(${DRIVER_NAME} PRIVATE MICENHANCER_TRACE)
endif()

configure_file(Info.plist.in "${CMAKE_CURRENT_BINARY_DIR}/Info.plist.in" @ONLY)
set_target_properties(${DRIVER_NAME} PROPERTIES
  BUNDLE TRUE
  BUNDLE_EXTENSION "driver"
  PREFIX ""
  SUFFIX ""
  OUTPUT_NAME "${DRIVER_NAME}"
  MACOSX_BUNDLE_INFO_PLIST "${CMAKE_CURRENT_BINARY_DIR}/Info.plist.in"
  MACOSX_BUNDLE_BUNDLE_NAME "${DRIVER_NAME}"
  MACOSX_BUNDLE_BUNDLE_VERSION "${DRIVER_VERSION}"
  MACOSX_BUNDLE_SHORT_VERSION_STRING "${DRIVER_VERSION}"
  MACOSX_BUNDLE_GUI_IDENTIFIER "${DRIVER_IDENTIFIER}"
  MACOSX_BUNDLE_COPYRIGHT "Copyright (c) Mic Enhancer"
  LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}"
)

add_custom_command(TARGET ${DRIVER_NAME} POST_BUILD
  COMMAND codesign --force --sign "${CODESIGN_ID}" "${CMAKE_CURRENT_BINARY_DIR}/${DRIVER_NAME}.driver"
  COMMENT "Signing ${DRIVER_NAME}.driver (${CODESIGN_ID})"
  VERBATIM
)

# Loopback test helper (not installed): plays a tone into the hidden sink and
# reports the devices' visibility.
find_program(SWIFTC swiftc)
if(SWIFTC)
  add_custom_command(
    OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/sinkcheck"
    COMMAND "${SWIFTC}" -O -swift-version 5 -o "${CMAKE_CURRENT_BINARY_DIR}/sinkcheck"
            "${CMAKE_CURRENT_SOURCE_DIR}/test/sinkcheck.swift"
    DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/test/sinkcheck.swift"
    COMMENT "Building sinkcheck test helper"
    VERBATIM
  )
  add_custom_target(sinkcheck-tool ALL DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/sinkcheck")
endif()
