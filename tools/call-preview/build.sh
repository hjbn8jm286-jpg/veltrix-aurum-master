#!/bin/bash
set -eu
cd "$(dirname "$0")"
root=../..
stage="$root/native/macos/AURUMIV/Sources/AURUMIV/CallStage.swift"
cmp "$stage" "$root/native/ios/AURUMIV/Sources/AURUMIV/CallStage.swift"
dest=${1:?Pass an absolute output directory}
art=${2:?Pass the absolute folder containing local.png and remote.png}
app="$dest/CallPreview.app"
if [[ -e "$app" ]]; then echo "Choose an empty destination" >&2;exit 1;fi
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$art/local.png" "$art/remote.png" "$root/native/macos/AURUMIV/Assets/AppIcon.icns" "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.veltrix.aurumiv.callstylepreview</string>
<key>CFBundleName</key><string>AURUM IV 通话预览</string>
<key>CFBundleExecutable</key><string>CallPreview</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>13.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST

flags=(-parse-as-library -warnings-as-errors -target arm64-apple-macosx13.0)
swiftc "${flags[@]}" "$stage" LayoutTests.swift -o "$dest/CallLayoutTests"
"$dest/CallLayoutTests"
if [[ "${3:-}" == "--test" ]]; then flags+=(-D SMOKE);fi
swiftc "${flags[@]}" "$stage" Preview.swift -o "$app/Contents/MacOS/CallPreview"
codesign --force --sign - --timestamp=none "$app"
codesign --verify --deep --strict "$app"
if [[ "${3:-}" == "--test" ]]; then
    "$app/Contents/MacOS/CallPreview" -ApplePersistenceIgnoreState YES
else
    ditto -c -k --keepParent "$app" "$dest/AURUM-IV-Call-Preview.zip"
fi
