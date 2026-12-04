# AURUM IV Aurelia 0.2.0 — Acceptance Snapshot

> Internal experimental only. Does **not** claim production communication security.

## Regression

- Historical 0.1 suite retained and passing
- Aurelia additions: Olm preferred backend, TLS transport, fuzz
- **Evidence:** `reports/test-run-aurelia.txt` — **57 tests, OK** (2026-12-04)

## P0 crypto

| Item | Status |
|---|---|
| Threat model | `docs/AURELIA-THREAT-MODEL.md` |
| Library evaluation | `docs/AURELIA-CRYPTO-EVAL.md` — vodozemac Apache-2.0 preferred; libsignal AGPL rejected |
| Mature implementation | `native/crypto-core` + Python bridge; **client messaging path** with `prefer_olm=True` (`aurum-iv/2`) |
| Legacy path | Default `prefer_olm=False` keeps historical `aurum-iv/1` regressions green |
| Legacy fuzz | 64 random bit-flips + header mutation matrix |
| Aikido static scan | **NOT completed** (login required) |
| Independent crypto audit | **not_performed** (explicitly ≠ static scan) |

## P0 cross-device

| Item | Status |
|---|---|
| TLS relay + pinned client trust | Implemented & tested (`tests/test_tls_transport.py`) |
| Reconnect / backoff | Implemented in `RelayHTTPClient` |
| Offline sync / dedupe | Retained from 0.1 (relay msg_id + ratchet/Olm) |
| LAN host/peer scripts | `scripts/run_lan_tls_demo.py`, `scripts/run_lan_peer_client.py` |
| **Physical two-device evidence** | **NOT claimed** — no second physical device joined this session; same-host dual clients explicitly excluded |

## P1 native / aesthetics / VOS

| Item | Status |
|---|---|
| macOS shell | `native/macos/run_aurelia_macos.py` (host-bridge; not notarized .app) |
| iOS | Not started |
| UI Aurelia pass | CSS/space/typography/Sovereign naming updated; seven spaces retained with real closed loops from 0.1 |
| Romantica registry | Audited `aurum-iv-registration` @ `cc3e285`; status remains `planned` until Shell embed |

## Required user actions to continue acceptance

1. Sign in to Aikido (`/aikido:setup` or `AIKIDO_API_KEY`) and re-request scan
2. Run LAN TLS host on this Mac and peer client on a **second physical device**; capture logs + Safety Number screenshots
3. Decide AGPL policy if ever reconsidering libsignal (currently rejected)
4. Merge Romantica `aurum-iv-registration` when ready (do not flip to `live` yet)
