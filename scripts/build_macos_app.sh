#!/usr/bin/env bash
# Assemble a development AURUM IV.app (unsigned). No notarization / no paid certs.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/dist/AURUM IV.app}"
BIN="$OUT/Contents/MacOS"
RES="$OUT/Contents/Resources"
mkdir -p "$BIN" "$RES"

# Prefer SwiftPM binary when toolchain available; else Python launcher stub.
if command -v swift >/dev/null 2>&1; then
  (cd "$ROOT/native/macos/AURUMIV" && swift build -c release 2>/tmp/aurum-swift-build.log) || {
    echo "Swift build failed (see /tmp/aurum-swift-build.log); installing Python launcher stub into .app"
    cat > "$BIN/AURUM IV" <<'EOF'
#!/bin/bash
DIR="$(cd "$(dirname "$0")/../Resources/AURUM-IV" && pwd)"
export PYTHONPATH="$DIR"
export AURUM_PREFER_OLM=1 AURUM_REQUIRE_OLM=1
exec /usr/bin/env python3 "$DIR/native/macos/run_aeternum_runtime.py" \
  --data-dir "$HOME/Library/Application Support/AURUM-IV-Aeternum" \
  --name Traveler
EOF
    chmod +x "$BIN/AURUM IV"
  }
  if [[ -x "$ROOT/native/macos/AURUMIV/.build/release/AURUMIV" ]]; then
    cp "$ROOT/native/macos/AURUMIV/.build/release/AURUMIV" "$BIN/AURUM IV"
  fi
else
  echo "swift not found; using Python launcher stub"
  cat > "$BIN/AURUM IV" <<'EOF'
#!/bin/bash
DIR="$(cd "$(dirname "$0")/../Resources/AURUM-IV" && pwd)"
export PYTHONPATH="$DIR"
export AURUM_PREFER_OLM=1 AURUM_REQUIRE_OLM=1
exec /usr/bin/env python3 "$DIR/native/macos/run_aeternum_runtime.py" \
  --data-dir "$HOME/Library/Application Support/AURUM-IV-Aeternum" \
  --name Traveler
EOF
  chmod +x "$BIN/AURUM IV"
fi

rsync -a --delete \
  --exclude '.git' --exclude 'native/crypto-core/target' --exclude 'dist' --exclude '.build' \
  "$ROOT/" "$RES/AURUM-IV/"

# Ensure crypto-core binary is present inside the bundle when built on this machine.
if [[ -x "$ROOT/native/crypto-core/target/release/aurum-crypto-core" ]]; then
  mkdir -p "$RES/AURUM-IV/native/bin"
  cp "$ROOT/native/crypto-core/target/release/aurum-crypto-core" "$RES/AURUM-IV/native/bin/"
fi

cat > "$OUT/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>AURUM IV</string>
  <key>CFBundleDisplayName</key><string>AURUM IV</string>
  <key>CFBundleIdentifier</key><string>com.veltrix.aurum-iv.aeternum</string>
  <key>CFBundleVersion</key><string>0.3.0</string>
  <key>CFBundleShortVersionString</key><string>0.3.0</string>
  <key>CFBundleExecutable</key><string>AURUM IV</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSUserNotificationAlertStyle</key><string>banner</string>
</dict>
</plist>
EOF

echo "Built (unsigned, internal): $OUT"
echo "Notarization/signing intentionally skipped — requires authorized certificates."
