#!/bin/bash
set -eu
pkg=native/macos/AURUMIV
swift build --package-path "$pkg" --target AURUMCore -j 4
dir="$pkg/.build/debug"
swiftc -parse-as-library -target "$(uname -m)-apple-macosx13.0" -I "$dir/Modules" -I native/aurum-core/include "${2:-scripts/CallSoak.swift}" "$dir"/AURUMCore.build/*.swift.o "$dir/libaurum_core.a" -o "$1"
