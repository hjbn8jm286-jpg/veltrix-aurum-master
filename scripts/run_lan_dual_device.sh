#!/usr/bin/env bash
# LAN dual-peer harness — binds relay on 0.0.0.0 so peers on the same Wi-Fi / hotspot can join.
#
# Modes:
#   default     — start relay + Mac peer A (wait for physical second device)
#   --pair-lan  — also launch peer B on THIS Mac using LAN IP (not loopback) for stronger
#                 same-host LAN path evidence. Still ≠ physical_dual_device acceptance.
#
# Same-host loopback-only demo: scripts/run_native_macos_pair_demo.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RELAY_PORT="${AURUM_DEMO_RELAY_PORT:-8790}"
APP="${AURUM_APP_PATH:-$ROOT/dist/AURUM IV.app}"
BIN="$APP/Contents/MacOS/AURUM IV"
PASS_A="${AURUM_PASSPHRASE:-demo-native-passphrase-A}"
PASS_B="${AURUM_DEMO_PASS_B:-demo-native-passphrase-B}"
DATA="${AURUM_DATA_DIR:-$ROOT/.demo-lan}"
MEDIA_PORT_A="${AURUM_MEDIA_LISTEN_PORT_A:-19001}"
MEDIA_PORT_B="${AURUM_MEDIA_LISTEN_PORT_B:-19002}"
MODE="${1:-}"
STAMP="$(date -u +%Y%m%d)"
REPORT_DIR="$ROOT/reports/physical-dual-device-$STAMP"
mkdir -p "$DATA/relay" "$DATA/peer_a/device" "$DATA/peer_b/device" "$REPORT_DIR"

cd "$ROOT"

LAN_IP="$(ipconfig getifaddr en0 2>/dev/null || true)"
if [[ -z "$LAN_IP" ]]; then
  LAN_IP="$(ipconfig getifaddr en1 2>/dev/null || true)"
fi
if [[ -z "$LAN_IP" ]]; then
  echo "ERROR: no LAN IP on en0/en1" >&2
  exit 1
fi

RELAY_URL="http://${LAN_IP}:${RELAY_PORT}"
echo "[lan] Mac LAN IP : $LAN_IP"
echo "[lan] Relay URL  : $RELAY_URL"
echo "[lan] Media A/B  : ${LAN_IP}:${MEDIA_PORT_A} ↔ ${LAN_IP}:${MEDIA_PORT_B}"
echo "[lan] Peer device should set:"
echo "      AURUM_RELAY_URL=$RELAY_URL"
echo "      AURUM_MEDIA_PEER=${LAN_IP}:${MEDIA_PORT_A}"

if [[ ! -x "$BIN" ]]; then
  bash "$ROOT/scripts/build_macos_app.sh" "$APP"
fi

echo "[lan] seeding vaults via LAN relay ..."
rm -f "$DATA/relay.ready"
nohup python3 - <<PY > /tmp/aurum-lan-relay.log 2>&1 &
from pathlib import Path
import sys
sys.path.insert(0, r"$ROOT")
from aurum_iv.server import create_relay_server
relay, _ = create_relay_server(Path(r"$DATA") / "relay", "0.0.0.0", int("$RELAY_PORT"))
print("RELAY_UP", flush=True)
Path(r"$DATA/relay.ready").write_text(r"$RELAY_URL" + "\n", encoding="utf-8")
relay.serve_forever()
PY
RELAY_PID=$!

for i in $(seq 1 40); do
  if [[ -f "$DATA/relay.ready" ]]; then break; fi
  sleep 0.25
done
if [[ ! -f "$DATA/relay.ready" ]]; then
  echo "ERROR: relay did not start" >&2
  kill "$RELAY_PID" 2>/dev/null || true
  exit 1
fi

python3 - <<PY
from pathlib import Path
import sys
sys.path.insert(0, r"$ROOT")
from aurum_iv.client import AurumClient
data = Path(r"$DATA")
url = r"$RELAY_URL"
a = AurumClient(data / "peer_a" / "device", url, r"$PASS_A", display_name="Mac-A", device_label="LAN Peer A")
b = AurumClient(data / "peer_b" / "device", url, r"$PASS_B", display_name="Mac-B", device_label="LAN Peer B")
if not a.binding_status().get("bound"):
    inv = a.create_invite()
    b.accept_invite(inv["invite_code"], inv["invite_token"])
    a.confirm_invite(inv["invite_id"], b.vid)
    a.send_text("LAN 双端：绑定完成。")
    b.sync()
    print("SEEDED", a.vid, b.vid)
else:
    print("ALREADY_BOUND", a.vid, b.vid)
PY

pkill -f "/Contents/MacOS/AURUM IV" 2>/dev/null || true
sleep 0.5

EVIDENCE="$REPORT_DIR/lan-endpoints.txt"
{
  echo "lan_ip=$LAN_IP"
  echo "relay_url=$RELAY_URL"
  echo "media_a=${LAN_IP}:${MEDIA_PORT_A}"
  echo "media_b=${LAN_IP}:${MEDIA_PORT_B}"
  echo "mode=${MODE:-relay_plus_peer_a}"
  echo "started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "physical_dual_device=false"
  echo "note=physical_dual_device remains false until a second physical host completes bind+chat+letter+call"
} > "$EVIDENCE"
echo "[lan] wrote $EVIDENCE"

echo "[lan] launching Peer A (Mac-A) ..."
nohup env \
  AURUM_DATA_DIR="$DATA/peer_a" \
  AURUM_RELAY_URL="$RELAY_URL" \
  AURUM_PASSPHRASE="$PASS_A" \
  AURUM_DISPLAY_NAME="Mac-A" \
  AURUM_MEDIA_LISTEN_PORT="$MEDIA_PORT_A" \
  AURUM_MEDIA_PEER="${LAN_IP}:${MEDIA_PORT_B}" \
  "$BIN" >/tmp/aurum-lan-a.log 2>&1 &
PID_A=$!

PIDS=("$PID_A" "$RELAY_PID")

if [[ "$MODE" == "--pair-lan" ]]; then
  sleep 1.2
  echo "[lan] launching Peer B on LAN IP (same-host; not physical acceptance) ..."
  nohup env \
    AURUM_DATA_DIR="$DATA/peer_b" \
    AURUM_RELAY_URL="$RELAY_URL" \
    AURUM_PASSPHRASE="$PASS_B" \
    AURUM_DISPLAY_NAME="Mac-B" \
    AURUM_MEDIA_LISTEN_PORT="$MEDIA_PORT_B" \
    AURUM_MEDIA_PEER="${LAN_IP}:${MEDIA_PORT_A}" \
    "$BIN" >/tmp/aurum-lan-b.log 2>&1 &
  PID_B=$!
  PIDS+=("$PID_B")
  echo "[lan] Peer A pid=$PID_A  Peer B pid=$PID_B  relay=$RELAY_PID"
else
  echo "[lan] Peer A pid=$PID_A relay=$RELAY_PID"
  echo "[lan] Waiting for second physical device on $RELAY_URL"
fi

printf 'relay=%s\na=%s\nb=%s\nrelay_url=%s\n' "$RELAY_PID" "$PID_A" "${PID_B:-}" "$RELAY_URL" \
  > "$REPORT_DIR/running-pids.txt"

echo "[lan] logs: /tmp/aurum-lan-a.log /tmp/aurum-lan-b.log /tmp/aurum-lan-relay.log"
echo "[lan] Ctrl+C to stop."
cleanup() {
  for p in "${PIDS[@]:-}"; do kill "$p" 2>/dev/null || true; done
}
trap cleanup EXIT INT TERM
# Keep alive while children run (do not exit early if one GUI peer is still up).
while true; do
  alive=0
  for p in "${PIDS[@]}"; do
    if kill -0 "$p" 2>/dev/null; then alive=1; fi
  done
  [[ "$alive" -eq 1 ]] || break
  sleep 2
done
