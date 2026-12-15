#!/usr/bin/env bash
set -euo pipefail
umask 022
export LC_ALL=C

# Cross-builds the Rust sovereign multi-plane engine (`native/relaychat_nostr`)
# for Linux desktop, Android (`jniLibs/{arm64-v8a,armeabi-v7a,x86_64}`), and
# iOS (`RelayChatNostr.xcframework`).

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRATE_DIR="$REPO_ROOT/native/relaychat_nostr"
APP_DIR="$REPO_ROOT/apps/relaychat"

usage() {
  cat <<'EOF'
Usage: scripts/build_mobile_native.sh [--linux] [--macos] [--windows] [--android] [--ios] [--all]

Options:
  --linux    Build release librelaychat_nostr.so for Linux x86_64/aarch64
  --macos    Build release librelaychat_nostr.dylib for macOS (arm64/x86_64)
  --windows  Build release relaychat_nostr.dll for Windows x86_64
  --android  Cross-compile Android JNI .so libraries via cargo-ndk into android/app/src/main/jniLibs/
  --ios      Cross-compile iOS device + simulator static libraries into ios/Frameworks/RelayChatNostr.xcframework
  --all      Build all targets supported on the current host OS
  --help     Show this help message
EOF
}

BUILD_LINUX=0
BUILD_MACOS=0
BUILD_WINDOWS=0
BUILD_ANDROID=0
BUILD_IOS=0

if [[ $# -eq 0 ]]; then
  case "$(uname -s)" in
    Darwin) BUILD_MACOS=1 ;;
    MINGW*|MSYS*|CYGWIN*) BUILD_WINDOWS=1 ;;
    *) BUILD_LINUX=1 ;;
  esac
fi

for arg in "$@"; do
  case "$arg" in
    --linux) BUILD_LINUX=1 ;;
    --macos) BUILD_MACOS=1 ;;
    --windows) BUILD_WINDOWS=1 ;;
    --android) BUILD_ANDROID=1 ;;
    --ios) BUILD_IOS=1 ;;
    --all)
      if [[ "$(uname -s)" == "Darwin" ]]; then
        BUILD_MACOS=1
        BUILD_IOS=1
      else
        BUILD_LINUX=1
      fi
      BUILD_ANDROID=1
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      usage >&2
      exit 1
      ;;
  esac
done

if [[ "$BUILD_LINUX" -eq 1 ]]; then
  echo "[RelayChat] Building Linux release engine (librelaychat_nostr.so)..."
  (cd "$CRATE_DIR" && cargo build --release --lib --locked)
  test -s "$CRATE_DIR/target/release/librelaychat_nostr.so"
  echo "[RelayChat] Linux artifact ready: $CRATE_DIR/target/release/librelaychat_nostr.so"
fi

if [[ "$BUILD_MACOS" -eq 1 ]]; then
  echo "[RelayChat] Building macOS release engine (librelaychat_nostr.dylib)..."
  (cd "$CRATE_DIR" && cargo build --release --lib --locked)
  test -s "$CRATE_DIR/target/release/librelaychat_nostr.dylib"
  echo "[RelayChat] macOS artifact ready: $CRATE_DIR/target/release/librelaychat_nostr.dylib"
fi

if [[ "$BUILD_WINDOWS" -eq 1 ]]; then
  echo "[RelayChat] Building Windows release engine (relaychat_nostr.dll)..."
  (cd "$CRATE_DIR" && cargo build --release --lib --locked)
  test -s "$CRATE_DIR/target/release/relaychat_nostr.dll"
  echo "[RelayChat] Windows artifact ready: $CRATE_DIR/target/release/relaychat_nostr.dll"
fi

if [[ "$BUILD_ANDROID" -eq 1 ]]; then
  if ! command -v cargo-ndk >/dev/null 2>&1; then
    echo "Error: cargo-ndk is required for --android (install via: cargo install cargo-ndk)" >&2
    exit 1
  fi
  JNI_OUT="$APP_DIR/android/app/src/main/jniLibs"
  mkdir -p "$JNI_OUT"
  echo "[RelayChat] Building Android JNI libraries (arm64-v8a, armeabi-v7a, x86_64)..."
  (
    cd "$CRATE_DIR"
    if command -v rustup >/dev/null 2>&1; then
      rustup target add aarch64-linux-android armv7-linux-androideabi x86_64-linux-android
    fi
    cargo ndk \
      -P 26 \
      -t arm64-v8a \
      -t armeabi-v7a \
      -t x86_64 \
      -o "$JNI_OUT" \
      build --release --lib --locked
  )
  for abi in arm64-v8a armeabi-v7a x86_64; do
    test -s "$JNI_OUT/$abi/librelaychat_nostr.so"
    if [[ -n "${RELAYCHAT_ANDROID_ASR_JNILIBS:-}" && -d "${RELAYCHAT_ANDROID_ASR_JNILIBS}/$abi" ]]; then
      for lib in librelaychat_sherpa.so librelaychat_crispasr.so libsherpa-onnx-c-api.so libonnxruntime.so; do
        if [[ -f "${RELAYCHAT_ANDROID_ASR_JNILIBS}/$abi/$lib" ]]; then
          cp -f "${RELAYCHAT_ANDROID_ASR_JNILIBS}/$abi/$lib" "$JNI_OUT/$abi/$lib"
        fi
      done
    fi
  done
  echo "[RelayChat] Android JNI libraries staged in: $JNI_OUT"
fi

if [[ "$BUILD_IOS" -eq 1 ]]; then
  if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: --ios requires macOS with Xcode command-line tools" >&2
    exit 1
  fi
  for tool in lipo xcodebuild; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "Error: $tool is required for --ios" >&2
      exit 1
    fi
  done
  IOS_OUT="$APP_DIR/ios/Frameworks"
  SIM_LIB_DIR="$CRATE_DIR/target/ios-sim-universal/release"
  mkdir -p "$IOS_OUT" "$SIM_LIB_DIR"
  echo "[RelayChat] Building iOS static libraries (aarch64-apple-ios, aarch64-apple-ios-sim, x86_64-apple-ios)..."
  (
    cd "$CRATE_DIR"
    export IPHONEOS_DEPLOYMENT_TARGET="15.0"
    if command -v rustup >/dev/null 2>&1; then
      rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
    fi
    cargo rustc --release --lib --locked --target aarch64-apple-ios --crate-type staticlib
    cargo rustc --release --lib --locked --target aarch64-apple-ios-sim --crate-type staticlib
    cargo rustc --release --lib --locked --target x86_64-apple-ios --crate-type staticlib
    lipo -create \
      "target/aarch64-apple-ios-sim/release/librelaychat_nostr.a" \
      "target/x86_64-apple-ios/release/librelaychat_nostr.a" \
      -output "$SIM_LIB_DIR/librelaychat_nostr.a"
    rm -rf "$IOS_OUT/RelayChatNostr.xcframework"
    xcodebuild -create-xcframework \
      -library "target/aarch64-apple-ios/release/librelaychat_nostr.a" \
      -library "$SIM_LIB_DIR/librelaychat_nostr.a" \
      -output "$IOS_OUT/RelayChatNostr.xcframework"
  )
  test -d "$IOS_OUT/RelayChatNostr.xcframework"
  echo "[RelayChat] iOS XCFramework staged in: $IOS_OUT/RelayChatNostr.xcframework"
fi
