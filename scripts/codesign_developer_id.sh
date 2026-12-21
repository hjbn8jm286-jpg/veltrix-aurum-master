#!/usr/bin/env bash
# Codesign + notarize AURUM IV.app (MedCore-style Developer ID + notarytool).
# Nested helpers (e.g. aurum-crypto-core) are signed inside-out before the app bundle.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION_LINE="$(python3 -B "$ROOT/scripts/aurum_release.py")"
read -r SHORT BUILD <<< "$VERSION_LINE"
APP="${1:-$ROOT/dist/candidates/$SHORT-$BUILD/AURUM IV.app}"
python3 -B "$ROOT/scripts/aurum_release.py" audit "$APP"
IDENTITY="${AURUM_CODESIGN_IDENTITY:-Developer ID Application: Zihao Dang (3P3Y8A46T6)}"
BUNDLE_ID="com.veltrix.aurum-iv.unificatio"
# Prefer dedicated aurum profile; medcore may still hold a stale Apple ID ASP entry.
DEFAULT_ISSUER="${AURUM_ASC_ISSUER:-8ca01e6f-0171-4fce-b870-628d109af1c0}"

if [[ ! -d "$APP" ]]; then
  echo "ERROR: app not found: $APP" >&2
  exit 1
fi

sign_nested() {
  local f
  while IFS= read -r f; do
    [[ -z "$f" ]] && continue
    # Main executable is covered by the final app codesign.
    [[ "$f" == "$APP/Contents/MacOS/"* ]] && continue
    echo "  nested: $f"
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$f"
  done < <(
    find "$APP" -type f \( -name '*.dylib' -o -name '*.so' -o -perm +111 \) 2>/dev/null \
      | while read -r x; do
          file "$x" 2>/dev/null | grep -q 'Mach-O' && printf '%s\n' "$x"
        done
  )
}

echo "[1/3] codesign nested Mach-O then app (runtime + timestamp)"
sign_nested
codesign --force --deep --options runtime --timestamp \
  --sign "$IDENTITY" \
  --identifier "$BUNDLE_ID" \
  "$APP"

echo "[2/3] codesign --verify --deep --strict"
codesign --verify --deep --strict --verbose=2 "$APP"

echo "[3/3] notarization"
REPORT_DIR="$ROOT/reports/notarization"
mkdir -p "$REPORT_DIR"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="$REPORT_DIR/notarize-$STAMP.txt"
ZIP="/tmp/aurum-iv-notarize.zip"
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"

prefer_key() {
  local preferred="$HOME/.appstoreconnect/private_keys/AuthKey_BAM63X4472.p8"
  if [[ -f "$preferred" ]]; then
    printf '%s\n' "$preferred"
    return
  fi
  ls "$HOME/.appstoreconnect/private_keys/"AuthKey_*.p8 2>/dev/null | head -1 || true
}

submit_and_staple() {
  # shellcheck disable=SC2068
  if xcrun notarytool submit "$ZIP" "$@" --wait --timeout 30m; then
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"
    spctl -a -vv -t execute "$APP" || true
    echo "NOTARY_STATUS=ACCEPTED"
    return 0
  fi
  return 1
}

{
  echo "app=$APP"
  echo "identity=$IDENTITY"
  echo "time=$STAMP"
  codesign -dv --verbose=4 "$APP" 2>&1 | sed -n '1,40p'
  echo "---"
  if [[ -n "${AURUM_NOTARY_PROFILE:-}" ]]; then
    echo "Submitting with profile $AURUM_NOTARY_PROFILE"
    submit_and_staple --keychain-profile "$AURUM_NOTARY_PROFILE" || echo "NOTARY_STATUS=BLOCKED_PROFILE"
  elif xcrun notarytool history --keychain-profile aurum >/dev/null 2>&1; then
    echo "Submitting with keychain-profile aurum"
    submit_and_staple --keychain-profile aurum || echo "NOTARY_STATUS=BLOCKED_PROFILE_AURUM"
  elif [[ -n "${AURUM_ASC_KEY:-}" && -n "${AURUM_ASC_KEY_ID:-}" && -n "${AURUM_ASC_ISSUER:-}" ]]; then
    echo "Submitting with Team ASC key (env)"
    submit_and_staple --key "$AURUM_ASC_KEY" --key-id "$AURUM_ASC_KEY_ID" --issuer "$AURUM_ASC_ISSUER" \
      || echo "NOTARY_STATUS=BLOCKED_ASC_AUTH_FAILED"
  else
    KEY_FILE="$(prefer_key)"
    if [[ -n "$KEY_FILE" ]]; then
      KEY_ID="$(basename "$KEY_FILE" .p8 | sed 's/^AuthKey_//')"
      echo "Submitting with ASC Team key $KEY_ID + issuer $DEFAULT_ISSUER"
      if submit_and_staple --key "$KEY_FILE" --key-id "$KEY_ID" --issuer "$DEFAULT_ISSUER"; then
        :
      else
        echo "NOTARY_STATUS=BLOCKED_ASC_AUTH_FAILED"
      fi
    else
      echo "NOTARY_STATUS=BLOCKED_NO_ASC_API_KEY"
      echo "Place AuthKey_*.p8 under ~/.appstoreconnect/private_keys/ and set AURUM_ASC_ISSUER or AURUM_NOTARY_PROFILE=aurum."
    fi
  fi
} | tee "$OUT"

cp -f "$OUT" "$REPORT_DIR/notarize-latest.txt"
echo "Wrote $OUT"
