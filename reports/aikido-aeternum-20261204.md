# Aikido static scan — Aeternum (2026-12-04)

Static application scan only. **Not** an independent cryptographic audit.

## Scope

`aikido_scan_paths` on 41 first-party Python/Rust/Swift/shell sources under `AURUM-IV` (`aeternum-0.3.0`).

## First result

6 findings:

| Rule | File | Action |
|---|---|---|
| AIK_python_B101 assert | `client/core.py` (2), `transport.py`, `ratchet.py`, `vodozemac_bridge.py` | Replaced with explicit exceptions |
| AIK_py_LFI open | `sdk_bridge.py` secure purge | Overwrite via `Path.write_bytes` on `*.enc` children only |

## Rescan

The five edited files: **0 issues**.

`independent_audit` remains `not_performed`. `production_clearance` remains false.
