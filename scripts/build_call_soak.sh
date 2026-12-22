#!/bin/bash
set -eu
pkg=native/macos/AURUMIV
swift build --package-path "$pkg" --target AURUMCore -j 4
dir="$pkg/.build/debug"
# SwiftPM can update the target object without rebuilding its product archive.
if [[ -f "$dir/AURUMCore.o" && -d "$dir/AURUMCore.swiftmodule" ]]; then
    core=(-I "$dir" "$dir/AURUMCore.o")
elif [[ -f "$dir/libAURUMCore.a" && -d "$dir/AURUMCore.swiftmodule" ]]; then
    core=(-I "$dir" "$dir/libAURUMCore.a")
else
    core=(-I "$dir/Modules" "$dir"/AURUMCore.build/*.swift.o)
fi
swiftc -F "$dir" -framework LiveKitWebRTC -Xlinker -rpath -Xlinker "$PWD/$dir" -parse-as-library -target "$(uname -m)-apple-macosx13.0" -I native/aurum-core/include "${2:-scripts/CallSoak.swift}" "${core[@]}" "$dir/libaurum_core.a" -o "$1"
