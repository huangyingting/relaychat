# Project-level configuration.
cmake_minimum_required(VERSION 3.13)
project(runner LANGUAGES CXX)

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "relaychat")
# The unique GTK application identifier for this application. See:
# https://wiki.gnome.org/HowDoI/ChooseApplicationID
set(APPLICATION_ID "io.relaychat.app")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(SET CMP0063 NEW)

# Load bundled libraries from the lib/ directory relative to the binary.
set(CMAKE_INSTALL_RPATH "$ORIGIN/lib")

# Root filesystem for cross-building.
if(FLUTTER_TARGET_PLATFORM_SYSROOT)
  set(CMAKE_SYSROOT ${FLUTTER_TARGET_PLATFORM_SYSROOT})
  set(CMAKE_FIND_ROOT_PATH ${CMAKE_SYSROOT})
  set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
  set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE ONLY)
  set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
  set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)
endif()

# Define build configuration options.
if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
  set(CMAKE_BUILD_TYPE "Debug" CACHE
    STRING "Flutter build mode" FORCE)
  set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
    "Debug" "Profile" "Release")
endif()

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_14)
  target_compile_options(${TARGET} PRIVATE -Wall -Werror)
  target_compile_options(${TARGET} PRIVATE "$<$<NOT:$<CONFIG:Debug>>:-O3>")
  target_compile_definitions(${TARGET} PRIVATE "$<$<NOT:$<CONFIG:Debug>>:NDEBUG>")
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# System-level dependencies.
find_package(PkgConfig REQUIRED)
pkg_check_modules(GTK REQUIRED IMPORTED_TARGET gtk+-3.0)

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)

# Only the install-generated bundle's copy of the executable will launch
# correctly, since the resources must in the right relative locations. To avoid
# people trying to run the unbundled copy, put it in a subdirectory instead of
# the default top-level location.
set_target_properties(${BINARY_NAME}
  PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${CMAKE_BINARY_DIR}/intermediates_do_not_run"
)


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
include(flutter/generated_plugins.cmake)


# === Installation ===
# By default, "installing" just makes a relocatable bundle in the build
# directory.
set(BUILD_BUNDLE_DIR "${PROJECT_BINARY_DIR}/bundle")
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "..." FORCE)
endif()

# Start with a clean build bundle directory every time.
install(CODE "
  file(REMOVE_RECURSE \"${BUILD_BUNDLE_DIR}/\")
  " COMPONENT Runtime)

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}/lib")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${CMAKE_CURRENT_SOURCE_DIR}/runner/relaychat_icon.png"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${CMAKE_CURRENT_SOURCE_DIR}/runner/relaychat.desktop"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

# Opt-in offline ASR (librelaychat_crispasr / librelaychat_sherpa, plus legacy
# VoxBar shim compatibility). Preserves $ORIGIN/lib + $ORIGIN/lib/crispasr layout.
set(RELAYCHAT_ASR_SOURCE_DIR "")
if(DEFINED ENV{RELAYCHAT_ASR_LIB_DIR} AND EXISTS "$ENV{RELAYCHAT_ASR_LIB_DIR}")
  set(RELAYCHAT_ASR_SOURCE_DIR "$ENV{RELAYCHAT_ASR_LIB_DIR}")
elseif(DEFINED ENV{RELAYCHAT_CRISPASR_LIB_DIR})
  set(RELAYCHAT_ASR_SOURCE_DIR "$ENV{RELAYCHAT_CRISPASR_LIB_DIR}")
  if((NOT EXISTS "${RELAYCHAT_ASR_SOURCE_DIR}/librelaychat_crispasr.so" AND
      NOT EXISTS "${RELAYCHAT_ASR_SOURCE_DIR}/libvoxbar_crispasr.so") OR
     NOT EXISTS "${RELAYCHAT_ASR_SOURCE_DIR}/crispasr/libcrispasr.so.1")
    message(FATAL_ERROR "Expected an ASR lib directory with relaychat_crispasr shim and crispasr/ runtime")
  endif()
endif()
if(NOT "${RELAYCHAT_ASR_SOURCE_DIR}" STREQUAL "")
  foreach(crisp_shim librelaychat_crispasr.so libvoxbar_crispasr.so)
    if(EXISTS "${RELAYCHAT_ASR_SOURCE_DIR}/${crisp_shim}")
      install(FILES "${RELAYCHAT_ASR_SOURCE_DIR}/${crisp_shim}"
        DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
    endif()
  endforeach()
  if(EXISTS "${RELAYCHAT_ASR_SOURCE_DIR}/crispasr")
    install(DIRECTORY "${RELAYCHAT_ASR_SOURCE_DIR}/crispasr"
      DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime
      FILES_MATCHING PATTERN "*.so*")
  endif()
  foreach(sherpa_lib librelaychat_sherpa.so libvoxbar_sherpa.so libsherpa-onnx-c-api.so libonnxruntime.so)
    if(EXISTS "${RELAYCHAT_ASR_SOURCE_DIR}/${sherpa_lib}")
      install(FILES "${RELAYCHAT_ASR_SOURCE_DIR}/${sherpa_lib}"
        DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
    endif()
  endforeach()
endif()
if(DEFINED ENV{RELAYCHAT_SHERPA_LIB_DIR} AND EXISTS "$ENV{RELAYCHAT_SHERPA_LIB_DIR}")
  set(SHERPA_LIB_DIR "$ENV{RELAYCHAT_SHERPA_LIB_DIR}")
  if((NOT EXISTS "${SHERPA_LIB_DIR}/librelaychat_sherpa.so" AND
      NOT EXISTS "${SHERPA_LIB_DIR}/libvoxbar_sherpa.so") OR
     NOT EXISTS "${SHERPA_LIB_DIR}/libsherpa-onnx-c-api.so")
    message(FATAL_ERROR "Expected a Sherpa-ONNX lib directory with librelaychat_sherpa.so and libsherpa-onnx-c-api.so")
  endif()
  foreach(sherpa_lib librelaychat_sherpa.so libvoxbar_sherpa.so libsherpa-onnx-c-api.so libonnxruntime.so)
    if(EXISTS "${SHERPA_LIB_DIR}/${sherpa_lib}")
      install(FILES "${SHERPA_LIB_DIR}/${sherpa_lib}"
        DESTINATION "${INSTALL_BUNDLE_LIB_DIR}" COMPONENT Runtime)
    endif()
  endforeach()
endif()

foreach(bundled_library ${PLUGIN_BUNDLED_LIBRARIES})
  install(FILES "${bundled_library}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endforeach(bundled_library)

# Copy the native assets provided by the build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/linux/")
install(DIRECTORY "${NATIVE_ASSETS_DIR}"
   DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
   COMPONENT Runtime)

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
if(NOT CMAKE_BUILD_TYPE MATCHES "Debug")
  install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# Bundle Rust native multi-plane engine (librelaychat_nostr.so) into lib/ at install time
# so rebuilds of native/relaychat_nostr are always picked up without re-running CMake configure.
set(RELAYCHAT_RUST_RELEASE_SO "${CMAKE_CURRENT_SOURCE_DIR}/../../../native/relaychat_nostr/target/release/librelaychat_nostr.so")
set(RELAYCHAT_RUST_DEBUG_SO "${CMAKE_CURRENT_SOURCE_DIR}/../../../native/relaychat_nostr/target/debug/librelaychat_nostr.so")
set(RELAYCHAT_IS_DEBUG_BUILD "$<CONFIG:Debug>")
install(CODE "
  if(EXISTS \"${RELAYCHAT_RUST_RELEASE_SO}\")
    file(INSTALL DESTINATION \"${INSTALL_BUNDLE_LIB_DIR}\" TYPE SHARED_LIBRARY FILES \"${RELAYCHAT_RUST_RELEASE_SO}\")
  elseif(\"${CMAKE_BUILD_TYPE}\" STREQUAL \"Debug\" AND EXISTS \"${RELAYCHAT_RUST_DEBUG_SO}\")
    file(INSTALL DESTINATION \"${INSTALL_BUNDLE_LIB_DIR}\" TYPE SHARED_LIBRARY FILES \"${RELAYCHAT_RUST_DEBUG_SO}\")
  else()
    message(FATAL_ERROR \"librelaychat_nostr.so not found for ${CMAKE_BUILD_TYPE} build; run 'cargo build --release' in native/relaychat_nostr first.\")
  endif()
" COMPONENT Runtime)
