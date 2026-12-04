# Aeternum Physical Dual-Device Runbook (zero extra spend)

> Same-host dual clients are **not** acceptance. Do not fabricate results.

## Goal

Mac hosts a TLS relay; a **second physical device** runs a peer client. Capture evidence for safety numbers, bidirectional text/attachments, reconnect, offline sync, unbind/rebind/revoke, and plaintext absence on the relay.

## External blockers (do not stop other engineering)

| Blocker | Owner | Status |
|---|---|---|
| Second physical device on same LAN | User | Required for P0 acceptance |
| Aikido login / API key | User | Static scan only — ≠ crypto audit |
| Independent crypto audit | External | Not performed |
| Apple signing/notarization certificates | User auth + cost | Prep only; no spend without approval |

## Host (Mac)

```bash
cd /Users/dangzihao/Documents/ChatGPT/AURUM-IV
cargo build --release --manifest-path native/crypto-core/Cargo.toml
mkdir -p native/bin && cp native/crypto-core/target/release/aurum-crypto-core native/bin/

# TLS LAN relay (binds all interfaces; self-signed + pin)
python3 scripts/run_lan_tls_demo.py --bind 0.0.0.0 --port 8790 --evidence-dir ~/aurum-evidence/host
```

Note the printed:

- Relay URL `https://<LAN-IP>:8790`
- CA path `relay.crt`
- Host Safety Number (after bind)

## Peer (second physical device)

Copy repo or a minimal peer kit + `aurum-crypto-core` binary for that OS/arch + `relay.crt`.

```bash
python3 scripts/run_lan_peer_client.py \
  --relay https://<LAN-IP>:8790 \
  --ca relay.crt \
  --name Peer \
  --evidence-dir ~/aurum-evidence/peer
```

Follow prompts: accept invite / confirm; compare Safety Numbers; exchange text + attachment; toggle Wi‑Fi for reconnect; unbind/rebind; revoke a device if available.

## Evidence collector

```bash
python3 scripts/capture_physical_evidence.py \
  --host-dir ~/aurum-evidence/host \
  --peer-dir ~/aurum-evidence/peer \
  --out ~/aurum-evidence/aeternum-physical-report.md
```

The report must include: timestamps, redacted VIDs, safety number match boolean, plaintext scan of relay DB/disk (`PASS`/`FAIL`), and explicit statement whether the peer was a **separate physical machine**.

## Pass criteria

1. Safety numbers match on both devices after bind  
2. Bidirectional text + encrypted attachment decrypt on peer only  
3. Disconnect ≥30s then reconnect delivers offline queue without corruption  
4. Unbind revokes relay access; rebind creates a new relationship id  
5. Device revoke blocks the revoked device immediately  
6. Relay DB/attachments/logs contain **no** private message plaintext  
7. Wire protocol for new sessions is `aurum-iv/2` (Olm)  
