#!/usr/bin/env bash
set -euo pipefail

# Cross-builds the Rust sovereign multi-plane engine (`native/relaychat_nostr`)
# for Linux desktop, Android (`jniLibs/{arm64-v8a,armeabi-v7a,x86_64}`), and
# iOS (`RelayChatNostr.xcframework`).

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRATE_DIR="$REPO_ROOT/native/relaychat_nostr"
APP_DIR="$REPO_ROOT/apps/relaychat_native_demo"

usage() {
  cat <<'EOF'
Usage: scripts/build_mobile_native.sh [--linux] [--android] [--ios] [--all]

Options:
  --linux    Build release librelaychat_nostr.so for Linux x86_64/aarch64
  --android  Cross-compile Android JNI .so libraries via cargo-ndk into android/app/src/main/jniLibs/
  --ios      Cross-compile iOS device + simulator static libraries into ios/Frameworks/RelayChatNostr.xcframework
  --all      Build all targets supported on the current host OS
  --help     Show this help message
EOF
}

BUILD_LINUX=0
BUILD_ANDROID=0
BUILD_IOS=0

if [[ $# -eq 0 ]]; then
  BUILD_LINUX=1
fi

for arg in "$@"; do
  case "$arg" in
    --linux) BUILD_LINUX=1 ;;
    --android) BUILD_ANDROID=1 ;;
    --ios) BUILD_IOS=1 ;;
    --all)
      BUILD_LINUX=1
      BUILD_ANDROID=1
      if [[ "$(uname -s)" == "Darwin" ]]; then
        BUILD_IOS=1
      fi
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
  (cd "$CRATE_DIR" && cargo build --release --lib)
  echo "[RelayChat] Linux artifact ready: $CRATE_DIR/target/release/librelaychat_nostr.so"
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
    rustup target add aarch64-linux-android armv7-linux-androideabi x86_64-linux-android
    cargo ndk \
      -t arm64-v8a \
      -t armeabi-v7a \
      -t x86_64 \
      -o "$JNI_OUT" \
      build --release --lib
  )
  echo "[RelayChat] Android JNI libraries staged in: $JNI_OUT"
fi

if [[ "$BUILD_IOS" -eq 1 ]]; then
  if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: --ios requires macOS with Xcode command-line tools" >&2
    exit 1
  fi
  IOS_OUT="$APP_DIR/ios/Frameworks"
  SIM_LIB_DIR="$CRATE_DIR/target/ios-sim-universal/release"
  mkdir -p "$IOS_OUT" "$SIM_LIB_DIR"
  echo "[RelayChat] Building iOS static libraries (aarch64-apple-ios, aarch64-apple-ios-sim, x86_64-apple-ios)..."
  (
    cd "$CRATE_DIR"
    rustup target add aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios
    cargo build --release --lib --target aarch64-apple-ios
    cargo build --release --lib --target aarch64-apple-ios-sim
    cargo build --release --lib --target x86_64-apple-ios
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
  echo "[RelayChat] iOS XCFramework staged in: $IOS_OUT/RelayChatNostr.xcframework"
fi
