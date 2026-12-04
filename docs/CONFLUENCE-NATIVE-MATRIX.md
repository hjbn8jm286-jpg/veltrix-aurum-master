# AURUM IV Native Migration Dependency Matrix (C5 audit — not claimed complete)

> Scenario G must pass before any `veltrix-native` / EL0 claim.

## Current Confluence honesty

| Claim | Status |
|---|---|
| host-bridge Confluence C1–C3 | in progress / partial |
| veltrix-native runtime | **not started** |
| Scenario G | **not run** |

## VOS / Veltrix-Native capability audit (read-only references)

Evidence bases (do not modify these trees from Confluence worktrees):

- `Veltrix-Native-net01` — Network Foundation 0.1 accepted (TCP, rustls TLS1.3, V-SHM, soak)
- `Veltrix-Native-vmail*` — V-Mail EL0 paths; **must not share DB/keys with AURUM**
- `Veltrix-Native-vtx` — VTX metering (orthogonal)

| Dependency | Present in Native trees? | AURUM need | Gap |
|---|---|---|---|
| EL0 userspace + ELF load | Yes (foundation) | Run aurum-crypto-core / CLI client | Port Python client → Rust/C-ABI |
| IPC / V-SHM | Yes | Blind envelope handoff | Adapter only; no plaintext |
| V-FS encrypted volume | Partial (VFSW) | Private message DB volume | Dedicated aurum volume + caps |
| VirtIO net + TCP/IP | Yes (net01) | Relay / peer transport | TLS outer only; keep Olm |
| CSPRNG | Yes (fail-closed) | Keygen / nonces | Wire into crypto-core |
| Crypto runtime (Olm) | Host `native/crypto-core` (vodozemac) | Session E2EE | `no_std` / EL0 packaging TBD |
| Window compositor + input | **Insufficient for GUI** | C6 GUI | Blocked until compositor ready |
| App runtime / V-Package on EL0 | Incomplete | Install/update | C3 host-bridge first |

## Migration order (mandatory)

1. Crypto core + identity + storage adapters as EL0 CLI (Scenario G)
2. Blind network adapter over VOS net (no DB merge with V-Mail)
3. Only then GUI / Letters / Memories / Constellation

## Forbidden shortcuts

- Do not substitute Linux/BSD kernel for Veltrix kernel
- Do not claim host Python / browser UI as Native
- Do not silently downgrade Olm → aurum-iv/1
