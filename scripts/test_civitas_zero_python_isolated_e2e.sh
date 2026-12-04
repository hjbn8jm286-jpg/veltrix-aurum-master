#!/bin/sh
# CIVITAS Chapter 13: True Zero-Python, Zero-Repo Isolated Native E2E Verification.
# Compiles the standalone Rust native verification binary, copies ONLY the compiled Mach-O
# binary to an isolated temp directory outside the git repo, strips PATH to /bin:/usr/bin
# with NO python/cargo/git/dev tools in sight, and executes full native parity checks.
set -eu

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ISO_DIR="$(mktemp -d /tmp/aurum-civitas-isolated.XXXXXX)"
trap 'rm -rf "$ISO_DIR"' EXIT

echo "=== Building standalone Rust native test binary ==="
BIN_PATH="$(cd "$REPO_DIR" && cargo test --manifest-path native/aurum-core/Cargo.toml --no-run --message-format=json \
  | /usr/bin/awk -F'"executable":"' '/"executable":"[^"]+aurum_core-/{split($2,a,"\""); print a[1]}' | tail -n 1)"

if [ ! -x "$BIN_PATH" ]; then
  echo "ERROR: could not locate compiled aurum_core test binary" >&2
  exit 1
fi

cp "$BIN_PATH" "$ISO_DIR/aurum_civitas_native_e2e"
mkdir -p "$ISO_DIR/tmp" "$ISO_DIR/empty_bin"

echo "=== Executing isolated native binary with ZERO Python, ZERO Repo, ZERO Dev Tools ==="
echo "  Isolated dir : $ISO_DIR"
echo "  Binary       : $ISO_DIR/aurum_civitas_native_e2e"
echo "  PATH         : $ISO_DIR/empty_bin (no python, no rustc, no git, no repo)"

cd "$ISO_DIR"
env -i PATH="$ISO_DIR/empty_bin" TMPDIR="$ISO_DIR/tmp" HOME="$ISO_DIR" \
  "$ISO_DIR/aurum_civitas_native_e2e" --nocapture

echo "=== CIVITAS ISOLATED ZERO-PYTHON E2E: 100% PASS ==="
