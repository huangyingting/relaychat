cmake_minimum_required(VERSION 3.16)
project(relaychat_asr LANGUAGES C)

# Builds first-party RelayChat offline ASR FFI shims:
#   - relaychat_sherpa   : SenseVoice Small (INT8 ONNX via sherpa-onnx)
#   - relaychat_crispasr : Cohere Transcribe 2.0 Nano (Q5_K GGUF via crispasr)
set(RELAYCHAT_ASR_TARGET "sherpa" CACHE STRING "Target shared library: sherpa or crispasr")
set(RELAYCHAT_SHERPA_INCLUDE_DIR "" CACHE PATH "Path to sherpa-onnx include directory (containing sherpa-onnx/c-api/c-api.h)")
set(RELAYCHAT_SHERPA_LIBS "" CACHE STRING "Semicolon-separated sherpa-onnx libraries")
set(RELAYCHAT_CRISPASR_INCLUDE_DIR "" CACHE PATH "Path to crispasr include directory (containing crispasr_session.h)")
set(RELAYCHAT_CRISPASR_LIBS "" CACHE STRING "Semicolon-separated crispasr libraries")

function(relaychat_configure_asr_target TARGET_NAME OUTPUT_NAME)
  set_target_properties(${TARGET_NAME} PROPERTIES
    C_STANDARD 11
    C_STANDARD_REQUIRED ON
    C_VISIBILITY_PRESET hidden
    OUTPUT_NAME "${OUTPUT_NAME}"
  )
  if(UNIX AND NOT APPLE)
    target_link_libraries(${TARGET_NAME} PRIVATE m)
    if(NOT ANDROID)
      target_link_libraries(${TARGET_NAME} PRIVATE pthread dl)
    endif()
    set_target_properties(${TARGET_NAME} PROPERTIES
      BUILD_RPATH "$ORIGIN"
      INSTALL_RPATH "$ORIGIN"
    )
  elseif(APPLE)
    set_target_properties(${TARGET_NAME} PROPERTIES
      BUILD_RPATH "@loader_path"
      INSTALL_RPATH "@loader_path"
    )
  endif()
endfunction()

if(RELAYCHAT_ASR_TARGET STREQUAL "sherpa")
  add_library(relaychat_sherpa SHARED relaychat_asr_shim.c)
  relaychat_configure_asr_target(relaychat_sherpa "relaychat_sherpa")
  if(RELAYCHAT_SHERPA_INCLUDE_DIR AND RELAYCHAT_SHERPA_LIBS)
    target_include_directories(relaychat_sherpa PRIVATE "${RELAYCHAT_SHERPA_INCLUDE_DIR}")
    target_link_libraries(relaychat_sherpa PRIVATE ${RELAYCHAT_SHERPA_LIBS})
    target_compile_definitions(relaychat_sherpa PRIVATE RELAYCHAT_ASR_WITH_SHERPA_ONNX=1)
  endif()
elseif(RELAYCHAT_ASR_TARGET STREQUAL "crispasr")
  add_library(relaychat_crispasr SHARED relaychat_asr_shim.c)
  relaychat_configure_asr_target(relaychat_crispasr "relaychat_crispasr")
  if(UNIX AND NOT APPLE)
    set_target_properties(relaychat_crispasr PROPERTIES
      BUILD_RPATH "$ORIGIN:$ORIGIN/crispasr"
      INSTALL_RPATH "$ORIGIN:$ORIGIN/crispasr"
    )
  elseif(APPLE)
    set_target_properties(relaychat_crispasr PROPERTIES
      BUILD_RPATH "@loader_path:@loader_path/crispasr"
      INSTALL_RPATH "@loader_path:@loader_path/crispasr"
    )
  endif()
  if(RELAYCHAT_CRISPASR_INCLUDE_DIR AND RELAYCHAT_CRISPASR_LIBS)
    target_include_directories(relaychat_crispasr PRIVATE "${RELAYCHAT_CRISPASR_INCLUDE_DIR}")
    target_link_libraries(relaychat_crispasr PRIVATE ${RELAYCHAT_CRISPASR_LIBS})
    target_compile_definitions(relaychat_crispasr PRIVATE RELAYCHAT_ASR_WITH_CRISPASR=1)
  endif()
else()
  message(FATAL_ERROR "Unsupported RELAYCHAT_ASR_TARGET=${RELAYCHAT_ASR_TARGET} (expected sherpa or crispasr)")
endif()

option(RELAYCHAT_ASR_BUILD_TESTS "Build C unit tests for relaychat_asr_shim" OFF)
if(RELAYCHAT_ASR_BUILD_TESTS)
  enable_testing()

  add_executable(test_relaychat_asr_stub tests/test_relaychat_asr_shim.c)
  set_target_properties(test_relaychat_asr_stub PROPERTIES C_STANDARD 11 C_STANDARD_REQUIRED ON)
  if(RELAYCHAT_ASR_TARGET STREQUAL "sherpa")
    target_link_libraries(test_relaychat_asr_stub PRIVATE relaychat_sherpa)
  else()
    target_link_libraries(test_relaychat_asr_stub PRIVATE relaychat_crispasr)
  endif()
  if(CMAKE_C_COMPILER_ID MATCHES "Clang|GNU")
    target_compile_options(test_relaychat_asr_stub PRIVATE -Wall -Wextra -Werror)
  endif()
  add_test(NAME relaychat_asr_stub_abi COMMAND test_relaychat_asr_stub)

  if(UNIX AND NOT ANDROID)
    add_executable(test_relaychat_asr_engines
      relaychat_asr_shim.c
      tests/test_relaychat_asr_shim.c
    )
    set_target_properties(test_relaychat_asr_engines PROPERTIES C_STANDARD 11 C_STANDARD_REQUIRED ON)
    target_include_directories(test_relaychat_asr_engines PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/tests/mock_headers")
    target_compile_definitions(test_relaychat_asr_engines PRIVATE
      RELAYCHAT_ASR_TEST_MOCK_ENGINES=1
      RELAYCHAT_ASR_WITH_SHERPA_ONNX=1
      RELAYCHAT_ASR_WITH_CRISPASR=1
    )
    target_link_libraries(test_relaychat_asr_engines PRIVATE m pthread dl)
    if(CMAKE_C_COMPILER_ID MATCHES "Clang|GNU")
      target_compile_options(test_relaychat_asr_engines PRIVATE -Wall -Wextra -Werror -fsanitize=address,undefined)
      target_link_options(test_relaychat_asr_engines PRIVATE -fsanitize=address,undefined)
    endif()
    add_test(NAME relaychat_asr_engines_asan COMMAND test_relaychat_asr_engines)
  endif()
endif()
