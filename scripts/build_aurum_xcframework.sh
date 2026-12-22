#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
# Use project-local targets even on machines with a global Cargo target directory.
unset CARGO_TARGET_DIR CARGO_BUILD_TARGET
export MACOSX_DEPLOYMENT_TARGET=13.0 IPHONEOS_DEPLOYMENT_TARGET=16.0
flags=(--locked --release)
case "${AURUM_CARGO_OFFLINE:-0}" in 1|--offline) flags+=(--offline) ;; esac
for project in crypto-core vendor/prisma-opera-bridge aurum-core; do
  cargo build "${flags[@]}" --manifest-path "native/$project/Cargo.toml" --target-dir "native/$project/target"
done
for platform in aarch64-apple-ios aarch64-apple-ios-sim; do
  cargo rustc "${flags[@]}" --manifest-path native/aurum-core/Cargo.toml \
    --target-dir native/aurum-core/target --lib --crate-type staticlib --target "$platform"
done
python3 -B scripts/package_ffi.py
bash scripts/prepare_rtc.sh
