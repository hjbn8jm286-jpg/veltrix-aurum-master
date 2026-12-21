#!/usr/bin/env bash
# Build true native macOS AURUM IV.app (CONFLUENTIA — Zero WKWebView, Zero localhost HTTP UI).
# Unsigned internal build; notarization/signing requires authorized Apple Developer certificates.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION_LINE="$(python3 -B "$ROOT/scripts/aurum_release.py")"
read -r SHORT BUILD <<< "$VERSION_LINE"
OUT="${1:-$ROOT/dist/candidates/$SHORT-$BUILD/AURUM IV.app}"
if [[ -e "$OUT" || -L "$OUT" || "$OUT" != *.app ]]; then
  echo "Choose a new .app output. Existing bundles are preserved." >&2
  exit 1
fi
BIN="$OUT/Contents/MacOS"
RES="$OUT/Contents/Resources"

command -v swift >/dev/null 2>&1 || {
  echo "ERROR: Swift toolchain is required to build true native AURUM IV.app (no web fallback allowed)." >&2
  exit 1
}

echo "[1/4] Building native SwiftUI + AppKit + PDFKit + AVFoundation binary (release)..."
(cd "$ROOT/native/macos/AURUMIV" && swift build -c release -j 3 --disable-index-store)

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
mkdir -p "$(dirname "$OUT")"
mkdir "$OUT"
mkdir -p "$BIN" "$RES/AURUM-IV"
cp "$SWIFT_BIN" "$BIN/AURUM IV"
chmod +x "$BIN/AURUM IV"

ICON_ICNS="$ROOT/native/macos/AURUMIV/Assets/AppIcon.icns"
if [[ -f "$ICON_ICNS" ]]; then
  cp "$ICON_ICNS" "$RES/AppIcon.icns"
else
  echo "WARNING: missing $ICON_ICNS — app will use default system icon" >&2
fi

# Copy business core & native IPC service ONLY — exclude aurum_iv/ui/static web files so
# the macOS app cannot depend on any HTML/CSS/JS UI assets.
python3 -B "$ROOT/scripts/aurum_release.py" stage "$RES/AURUM-IV"

# Ensure compiled Rust Apache-2.0 vodozemac 0.12 sidecar is bundled inside the .app.
if [[ -x "$ROOT/native/bin/aurum-crypto-core" ]]; then
  mkdir -p "$RES/AURUM-IV/native/bin"
  cp "$ROOT/native/bin/aurum-crypto-core" "$RES/AURUM-IV/native/bin/"
elif [[ -x "$ROOT/native/crypto-core/target/release/aurum-crypto-core" ]]; then
  mkdir -p "$RES/AURUM-IV/native/bin"
  cp "$ROOT/native/crypto-core/target/release/aurum-crypto-core" "$RES/AURUM-IV/native/bin/"
fi

# OPERA Prisma HOST_BRIDGE CLI (Universalis prisma-core) — full doc grant/revoke/migrate path.
mkdir -p "$RES/OperaHost" "$RES/AURUM-IV/native/bin"
OPERA_BRIDGE_SRC="$ROOT/native/macos/AURUMIV/Resources/OperaHost/prisma-opera-bridge"
if [[ ! -x "$OPERA_BRIDGE_SRC" ]]; then
  OPERA_BRIDGE_SRC="$HOME/Veltrix-Puritas/aurum-unitas/tools/prisma_opera_bridge/target/release/prisma-opera-bridge"
fi
if [[ -x "$OPERA_BRIDGE_SRC" ]]; then
  cp -f "$OPERA_BRIDGE_SRC" "$RES/OperaHost/prisma-opera-bridge"
  cp -f "$OPERA_BRIDGE_SRC" "$RES/AURUM-IV/native/bin/prisma-opera-bridge"
  chmod +x "$RES/OperaHost/prisma-opera-bridge" "$RES/AURUM-IV/native/bin/prisma-opera-bridge"
  echo "Bundled prisma-opera-bridge (HOST_BRIDGE) into app Resources/OperaHost"
else
  echo "WARNING: prisma-opera-bridge not found — OPERA Prisma host path will attest bridge=0" >&2
fi

echo "[4/4] Writing Info.plist ($SHORT-confluentia) with native macOS permissions..."
cat > "$OUT/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>AURUM IV</string>
  <key>CFBundleDisplayName</key><string>AURUM IV</string>
  <key>CFBundleIdentifier</key><string>com.veltrix.aurum-iv.unificatio</string>
  <key>CFBundleVersion</key><string>$BUILD</string>
  <key>CFBundleShortVersionString</key><string>$SHORT</string>
  <key>CFBundleExecutable</key><string>AURUM IV</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSUserNotificationAlertStyle</key><string>banner</string>
  <key>NSCameraUsageDescription</key><string>AURUM IV 仅在您主动发起 1:1 私人视频通话或拍摄短视频时使用摄像头，绝不后台采集。</string>
  <key>NSMicrophoneUsageDescription</key><string>AURUM IV 仅在您主动发起 1:1 私人通话、录制语音消息或拍摄短视频时使用麦克风。</string>
  <key>NSScreenCaptureUsageDescription</key><string>AURUM IV 仅在您主动开启 1:1 私人通话屏幕共享时采集屏幕画面，经 SFrame 加密发送给唯一连接对象，绝不后台录制。</string>
</dict>
</plist>
EOF

python3 -B "$ROOT/scripts/aurum_release.py" audit "$OUT"
echo "Built true native macOS app (unsigned, internal): $OUT"
echo "WebKit linked: NO | Localhost HTTP UI: NO | Static HTML/CSS/JS bundled: NO"
