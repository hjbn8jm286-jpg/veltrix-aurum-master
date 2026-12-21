#!/usr/bin/env bash
# Build, verify and exercise a new candidate without overwriting another build.
set -euo pipefail
cd "$(dirname "$0")/.."
export PYTHONDONTWRITEBYTECODE=1
unset AURUM_DATA_DIR AURUM_RELAY_URL AURUM_CORE_ROOT AURUM_PASSPHRASE AURUM_MODE AURUM_TEST_RELAY
read -r short build <<< "$(python3 scripts/aurum_release.py)"
app="${1:-$PWD/dist/candidates/$short-$build/AURUM IV.app}"
bash scripts/build_macos_app.sh "$app"
cargo test --manifest-path native/aurum-core/Cargo.toml --locked
python3 - <<'PY'
import unittest
suite = unittest.defaultTestLoader.discover('tests')
result = unittest.TextTestRunner(verbosity=2).run(suite)
if not result.wasSuccessful() or not result.testsRun or result.skipped:
    raise SystemExit('Python regression checks failed or skipped')
PY
python3 scripts/test_packaged_mac.py "$app"
python3 scripts/mac_tests.py
python3 scripts/test_delivery.py
python3 scripts/test_wake_delivery.py
python3 scripts/test_reliability.py "$app"
echo "PASS macOS host checks. iPad execution requires a separate run."
