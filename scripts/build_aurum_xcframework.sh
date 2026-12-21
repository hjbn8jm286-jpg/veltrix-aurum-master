#!/usr/bin/env bash
# Reproducibly builds the 3-platform Rust unified business & vodozemac 0.12 Olm core
# (macOS ARM64, iOS ARM64, iOS Simulator ARM64) and packages AurumCoreFFI.xcframework.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CORE_DIR="$ROOT/native/aurum-core"
OUT_XCF="$ROOT/native/xcframework/AurumCoreFFI.xcframework"
OFFLINE_FLAG="${AURUM_CARGO_OFFLINE:---offline}"

export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
cd "$CORE_DIR"
cargo test --locked $OFFLINE_FLAG
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)" cargo build --release --locked $OFFLINE_FLAG --target aarch64-apple-darwin
SDKROOT="$(xcrun --sdk iphoneos --show-sdk-path)" cargo build --release --locked $OFFLINE_FLAG --target aarch64-apple-ios
SDKROOT="$(xcrun --sdk iphonesimulator --show-sdk-path)" cargo build --release --locked $OFFLINE_FLAG --target aarch64-apple-ios-sim

rm -rf "$OUT_XCF"
mkdir -p "$(dirname "$OUT_XCF")"
DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}" xcodebuild -create-xcframework \
  -library target/aarch64-apple-darwin/release/libaurum_core.a -headers include \
  -library target/aarch64-apple-ios/release/libaurum_core.a -headers include \
  -library target/aarch64-apple-ios-sim/release/libaurum_core.a -headers include \
  -output "$OUT_XCF"

echo "Built 3-platform XCFramework: $OUT_XCF"
