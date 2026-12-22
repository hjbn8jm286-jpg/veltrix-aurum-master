#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$root/native/xcframework"
cd "$root/native/xcframework"
if test -d LiveKitWebRTC.xcframework; then exit 0; fi
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL --retry 3 https://github.com/livekit/webrtc-xcframework/releases/download/150.7871.04/LiveKitWebRTC.xcframework.zip -o "$tmp/rtc.zip"
echo "3b0aa4bee8d5596d6592b8d75bddc84391769849fd64c04b8e13c9e77ce6a82b  $tmp/rtc.zip" | shasum -a 256 -c -
ditto -xk "$tmp/rtc.zip" "$tmp"
mv "$tmp/LiveKitWebRTC.xcframework" .
