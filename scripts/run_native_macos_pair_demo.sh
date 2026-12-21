#!/usr/bin/env bash
# Launch a seeded dual-peer native AURUM IV demo on one Mac (shared HTTP relay).
# Same-host dual process ≠ physical dual-device acceptance.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DATA="${AURUM_DEMO_DATA_DIR:-$ROOT/.demo-native}"
RELAY_PORT="${AURUM_DEMO_RELAY_PORT:-8790}"
APP="${AURUM_APP_PATH:-$ROOT/dist/AURUM IV.app}"
BIN="$APP/Contents/MacOS/AURUM IV"
PASS_A="${AURUM_DEMO_PASS_A:-demo-native-passphrase-A}"
PASS_B="${AURUM_DEMO_PASS_B:-demo-native-passphrase-B}"
RELAY_URL="http://127.0.0.1:${RELAY_PORT}"

cd "$ROOT"

if [[ "${1:-}" == "--fresh" ]]; then
  rm -rf "$DATA"
fi
mkdir -p "$DATA/relay" "$DATA/peer_a/device" "$DATA/peer_b/device"

if [[ ! -x "$BIN" ]]; then
  echo "[demo] building native AURUM IV.app ..."
  bash "$ROOT/scripts/build_macos_app.sh" "$APP"
fi

rm -f "$DATA/relay.ready"
echo "[demo] starting shared relay on $RELAY_URL ..."
python3 - <<PY &
from pathlib import Path
import sys
ROOT = Path(r"$ROOT")
sys.path.insert(0, str(ROOT))
from aurum_iv.server import create_relay_server
data = Path(r"$DATA")
relay, _ = create_relay_server(data / "relay", "127.0.0.1", int("$RELAY_PORT"))
(data / "relay.ready").write_text(r"$RELAY_URL" + "\n", encoding="utf-8")
relay.serve_forever()
PY
RELAY_PY_PID=$!

for i in $(seq 1 40); do
  if [[ -f "$DATA/relay.ready" ]]; then break; fi
  sleep 0.25
done
if [[ ! -f "$DATA/relay.ready" ]]; then
  echo "ERROR: relay did not start" >&2
  kill "$RELAY_PY_PID" 2>/dev/null || true
  exit 1
fi

echo "[demo] seeding vaults (short-lived clients, then exit) ..."
python3 - <<PY
from pathlib import Path
import sys
ROOT = Path(r"$ROOT")
sys.path.insert(0, str(ROOT))
from aurum_iv.client import AurumClient

data = Path(r"$DATA")
url = r"$RELAY_URL"
a = AurumClient(data / "peer_a" / "device", url, r"$PASS_A", display_name="Iris", device_label="Native Peer A")
b = AurumClient(data / "peer_b" / "device", url, r"$PASS_B", display_name="Orion", device_label="Native Peer B")
if not a.binding_status().get("bound"):
    inv = a.create_invite()
    b.accept_invite(inv["invite_code"], inv["invite_token"])
    a.confirm_invite(inv["invite_id"], b.vid)
    a.send_text("你好，Orion。原生双端演示：亿万人海，唯一连接。")
    b.sync()
    b.send_text("Iris，收到了。端到端加密，中继只见密文。")
    a.sync()
    a.send_letter(title="第一封信", body="这封信只属于我们两个人。", stationery="gilded_folio")
    b.sync()
    a.add_memory(title="第一次通话", story="窗外在下雨，我们聊到很晚。", memory_date="2026-11-20")
    b.sync()
    print("SEEDED", a.vid, b.vid)
else:
    print("ALREADY_BOUND", a.vid, b.vid)
PY

pkill -f "/Contents/MacOS/AURUM IV" 2>/dev/null || true
sleep 0.6

MEDIA_PORT_A="${AURUM_MEDIA_LISTEN_PORT_A:-19001}"
MEDIA_PORT_B="${AURUM_MEDIA_LISTEN_PORT_B:-19002}"

echo "[demo] launching Peer A (Iris) media :$MEDIA_PORT_A → :$MEDIA_PORT_B ..."
AURUM_DATA_DIR="$DATA/peer_a" \
AURUM_RELAY_URL="$RELAY_URL" \
AURUM_PASSPHRASE="$PASS_A" \
AURUM_DISPLAY_NAME="Iris" \
AURUM_MEDIA_LISTEN_PORT="$MEDIA_PORT_A" \
AURUM_MEDIA_PEER="127.0.0.1:${MEDIA_PORT_B}" \
"$BIN" >/tmp/aurum-peer-a.log 2>&1 &
PID_A=$!

sleep 1.2
echo "[demo] launching Peer B (Orion) media :$MEDIA_PORT_B → :$MEDIA_PORT_A ..."
AURUM_DATA_DIR="$DATA/peer_b" \
AURUM_RELAY_URL="$RELAY_URL" \
AURUM_PASSPHRASE="$PASS_B" \
AURUM_DISPLAY_NAME="Orion" \
AURUM_MEDIA_LISTEN_PORT="$MEDIA_PORT_B" \
AURUM_MEDIA_PEER="127.0.0.1:${MEDIA_PORT_A}" \
"$BIN" >/tmp/aurum-peer-b.log 2>&1 &
PID_B=$!

echo "[demo] Peer A pid=$PID_A  Peer B pid=$PID_B  relay-py=$RELAY_PY_PID"
echo "[demo] media: A :$MEDIA_PORT_A ↔ B :$MEDIA_PORT_B (SFrame; sframeE2EEVerified=false)"
echo "[demo] logs: /tmp/aurum-peer-a.log /tmp/aurum-peer-b.log"
echo "[demo] Ctrl+C stops peers + relay."
echo "[demo] NOTE: same-host dual process ≠ physical_dual_device acceptance."
trap 'kill $PID_A $PID_B $RELAY_PY_PID 2>/dev/null || true' EXIT
wait
