#!/usr/bin/env bash
# Build true native macOS AURUM IV.app (NATIVITAS 0.6.0 — Zero WKWebView, Zero localhost HTTP UI).
# Unsigned internal build; notarization/signing requires authorized Apple Developer certificates.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/dist/AURUM IV.app}"
BIN="$OUT/Contents/MacOS"
RES="$OUT/Contents/Resources"

command -v swift >/dev/null 2>&1 || {
  echo "ERROR: Swift toolchain is required to build true native AURUM IV.app (no web fallback allowed)." >&2
  exit 1
}

if [[ ! -f "$ROOT/native/xcframework/AurumCoreFFI.xcframework/Info.plist" ]]; then
  echo "Building the macOS host library from native/aurum-core..."
  cargo build --release --locked --manifest-path "$ROOT/native/aurum-core/Cargo.toml" \
    --target-dir "$ROOT/native/aurum-core/target"
fi

echo "[1/4] Building native SwiftUI + AppKit + PDFKit + AVFoundation binary (release)..."
(cd "$ROOT/native/macos/AURUMIV" && swift build -c release)

SWIFT_BIN="$ROOT/native/macos/AURUMIV/.build/release/AURUMIV"
if [[ ! -x "$SWIFT_BIN" ]]; then
  echo "ERROR: Expected compiled binary at $SWIFT_BIN" >&2
  exit 1
fi

echo "[2/4] Verifying zero WebKit linkage on compiled Mach-O binary..."
if otool -L "$SWIFT_BIN" | grep -qi "WebKit"; then
  echo "ERROR: Compiled macOS binary unexpectedly links WebKit.framework! Aborting." >&2
  otool -L "$SWIFT_BIN" >&2
  exit 1
fi

echo "[3/4] Assembling standalone AURUM IV.app bundle (excluding web UI static assets)..."
rm -rf "$OUT"
mkdir -p "$BIN" "$RES/AURUM-IV"
cp "$SWIFT_BIN" "$BIN/AURUM IV"
chmod +x "$BIN/AURUM IV"

# Copy business core & native IPC service ONLY — exclude aurum_iv/ui/static web files so
# the macOS app cannot depend on any HTML/CSS/JS UI assets.
rsync -a \
  --exclude '.git' \
  --exclude 'dist' \
  --exclude 'artifacts' \
  --exclude 'tests' \
  --exclude 'docs' \
  --exclude 'reports' \
  --exclude 'aurum_iv/ui/static' \
  --exclude 'native/macos' \
  --exclude 'native/ios' \
  --exclude 'native/crypto-core/target' \
  --exclude 'native/aurum-core' \
  --exclude 'native/xcframework' \
  --exclude '__pycache__' \
  --exclude '*.pyc' \
  "$ROOT/" "$RES/AURUM-IV/"

# Ensure compiled Rust Apache-2.0 vodozemac 0.12 sidecar is bundled inside the .app.
if [[ -x "$ROOT/native/bin/aurum-crypto-core" ]]; then
  mkdir -p "$RES/AURUM-IV/native/bin"
  cp "$ROOT/native/bin/aurum-crypto-core" "$RES/AURUM-IV/native/bin/"
elif [[ -x "$ROOT/native/crypto-core/target/release/aurum-crypto-core" ]]; then
  mkdir -p "$RES/AURUM-IV/native/bin"
  cp "$ROOT/native/crypto-core/target/release/aurum-crypto-core" "$RES/AURUM-IV/native/bin/"
fi

echo "[4/4] Writing Info.plist (0.7.0-unificatio) with native macOS permissions..."
cat > "$OUT/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>AURUM IV</string>
  <key>CFBundleDisplayName</key><string>AURUM IV</string>
  <key>CFBundleIdentifier</key><string>com.veltrix.aurum-iv.unificatio</string>
  <key>CFBundleVersion</key><string>0.7.0</string>
  <key>CFBundleShortVersionString</key><string>0.7.0</string>
  <key>CFBundleExecutable</key><string>AURUM IV</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSUserNotificationAlertStyle</key><string>banner</string>
  <key>NSCameraUsageDescription</key><string>AURUM IV 仅在您主动发起 1:1 私人视频通话时使用摄像头，绝不后台采集。</string>
  <key>NSMicrophoneUsageDescription</key><string>AURUM IV 仅在您主动发起 1:1 私人通话或录制语音消息时使用麦克风。</string>
</dict>
</plist>
EOF

echo "Built true native macOS app (unsigned, internal): $OUT"
echo "WebKit linked: NO | Localhost HTTP UI: NO | Static HTML/CSS/JS bundled: NO"
