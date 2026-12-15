#!/usr/bin/env bash
set -euo pipefail
umask 022

# Builds first-party RelayChat native ASR shims (librelaychat_sherpa /
# librelaychat_crispasr) from native/relaychat_asr/.
#
# Example (Linux Sherpa-ONNX):
#   scripts/build_asr_native.sh --target sherpa \
#     --include-dir /path/to/sherpa-onnx/include \
#     --lib /path/to/libsherpa-onnx-c-api.so \
#     --out-dir /path/to/stage/lib
#
# Example (Android arm64-v8a Sherpa-ONNX):
#   ANDROID_NDK_HOME=/opt/android-sdk/ndk/27.2.12479018 \
#   scripts/build_asr_native.sh --target sherpa --android-abi arm64-v8a \
#     --include-dir /path/to/sherpa-onnx/include \
#     --lib /path/to/arm64-v8a/libsherpa-onnx-c-api.so \
#     --out-dir apps/relaychat/android/app/src/main/jniLibs/arm64-v8a

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_DIR="$REPO_ROOT/native/relaychat_asr"

TARGET="sherpa"
INCLUDE_DIR=""
LIB_PATH=""
OUT_DIR=""
ANDROID_ABI=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target) TARGET="$2"; shift 2 ;;
    --include-dir) INCLUDE_DIR="$2"; shift 2 ;;
    --lib) LIB_PATH="$2"; shift 2 ;;
    --out-dir) OUT_DIR="$2"; shift 2 ;;
    --android-abi) ANDROID_ABI="$2"; shift 2 ;;
    -h|--help)
      sed -n '4,22p' "$0"
      exit 0
      ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

if [[ -z "$INCLUDE_DIR" || -z "$LIB_PATH" || -z "$OUT_DIR" ]]; then
  echo "Required: --include-dir, --lib, --out-dir" >&2
  exit 1
fi

BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/relaychat-asr-build.XXXXXX")"
trap 'rm -rf "$BUILD_DIR"' EXIT

CMAKE_ARGS=(
  -S "$SRC_DIR"
  -B "$BUILD_DIR"
  -DCMAKE_BUILD_TYPE=Release
  "-DRELAYCHAT_ASR_TARGET=$TARGET"
)
if [[ "$TARGET" == "sherpa" ]]; then
  CMAKE_ARGS+=(
    "-DRELAYCHAT_SHERPA_INCLUDE_DIR=$INCLUDE_DIR"
    "-DRELAYCHAT_SHERPA_LIBS=$LIB_PATH"
  )
elif [[ "$TARGET" == "crispasr" ]]; then
  CMAKE_ARGS+=(
    "-DRELAYCHAT_CRISPASR_INCLUDE_DIR=$INCLUDE_DIR"
    "-DRELAYCHAT_CRISPASR_LIBS=$LIB_PATH"
  )
else
  echo "Unsupported target: $TARGET (expected sherpa or crispasr)" >&2
  exit 1
fi

if [[ -n "$ANDROID_ABI" ]]; then
  NDK="${ANDROID_NDK_HOME:?Set ANDROID_NDK_HOME for Android cross-compilation}"
  CMAKE_ARGS+=(
    "-DCMAKE_TOOLCHAIN_FILE=$NDK/build/cmake/android.toolchain.cmake"
    "-DANDROID_ABI=$ANDROID_ABI"
    "-DANDROID_PLATFORM=android-26"
  )
fi

cmake "${CMAKE_ARGS[@]}"
cmake --build "$BUILD_DIR" --config Release

mkdir -p "$OUT_DIR"
cp -P "$BUILD_DIR"/librelaychat_"${TARGET}".* "$OUT_DIR"/ 2>/dev/null || \
  cp -P "$BUILD_DIR"/relaychat_"${TARGET}".* "$OUT_DIR"/
echo "[RelayChat ASR] Staged relaychat_${TARGET} in: $OUT_DIR"
