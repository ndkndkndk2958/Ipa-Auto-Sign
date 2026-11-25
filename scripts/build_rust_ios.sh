#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUST_DIR="$ROOT_DIR/rust/ipa_signer_core"
POD_DIR="$ROOT_DIR/ios/IpaSignerCore"
HEADER_DIR="$POD_DIR/Classes"
XCFRAMEWORK_OUT="$POD_DIR/IpaSignerCore.xcframework"
TARGET_DIR="$RUST_DIR/target"

echo "==> Building Rust core for iOS device (aarch64-apple-ios)..."
IPHONEOS_DEPLOYMENT_TARGET=15.0 cargo build \
  --manifest-path "$RUST_DIR/Cargo.toml" \
  --release \
  --target aarch64-apple-ios

echo "==> Building Rust core for iOS simulator (aarch64-apple-ios-sim)..."
IPHONEOS_DEPLOYMENT_TARGET=15.0 cargo build \
  --manifest-path "$RUST_DIR/Cargo.toml" \
  --release \
  --target aarch64-apple-ios-sim

echo "==> Building Rust core host dylib for macOS tests..."
cargo build \
  --manifest-path "$RUST_DIR/Cargo.toml" \
  --release

echo "==> Creating IpaSignerCore.xcframework..."
rm -rf "$XCFRAMEWORK_OUT"
mkdir -p "$POD_DIR/.headers_xc"
cp "$HEADER_DIR/ipa_signer_core.h" "$POD_DIR/.headers_xc/"

xcodebuild -create-xcframework \
  -library "$TARGET_DIR/aarch64-apple-ios/release/libipa_signer_core.a" \
  -headers "$POD_DIR/.headers_xc" \
  -library "$TARGET_DIR/aarch64-apple-ios-sim/release/libipa_signer_core.a" \
  -headers "$POD_DIR/.headers_xc" \
  -output "$XCFRAMEWORK_OUT"

rm -rf "$POD_DIR/.headers_xc"

echo "==> Done:"
echo "    XCFramework: $XCFRAMEWORK_OUT"
echo "    macOS dylib: $TARGET_DIR/release/libipa_signer_core.dylib"
