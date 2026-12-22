# Mac runtime selection

The app treats `AURUM_DATA_DIR` as a base directory. VITA and OPERA use
`modes/vita` and `modes/opera` beneath it. The same rules apply to the default base.

| Case | Runtime and reason |
| --- | --- |
| Fresh VITA, default or custom | Embedded Rust creates the first identity. |
| VITA with only Rust state | Embedded Rust reopens `aurum_rust_state.enc`. Unlock failure stops startup. |
| VITA with a hybrid device | Python stdio opens `device/aurum_client.sqlite3` with the existing account, device and Olm records. Only that core supports the full hybrid identity and history. Keep the packaged worker, Python and its dependencies. |
| Relay alone, missing device database, mixed formats or unknown data in an otherwise uninitialized vault | Stop. Restore the complete original vault or check the base path. No other backend is tried. |
| `AURUM_FORCE_HYBRID=1` in either mode | Explicit opt-in to the Python worker, including first creation. Takes precedence over Rust preferences. Refused on Rust state or ambiguous data. |
| `AURUM_ZERO_PYTHON=1` or `preferZeroPython` without forced hybrid | VITA requires Rust. A hybrid vault produces an error. |
| OPERA by default | Swift `OperaEngine` and `OperaLocalStore` use the OPERA workspace and the Rust `prisma-opera-bridge` for Prisma commands. Existing messaging vaults stay closed. |

Creation tolerates Finder and boot metadata, the mode layout and preferences,
and OPERA's own workspace directories in OPERA. A pre-mode Rust state can
still be copied into an empty VITA directory. A loose legacy database or a
base-level hybrid device is not an empty root. Keep the original files together
and check the selected root before retrying. A failed Python launch never
starts Rust. A restarted worker requires an existing identity.

## Why hybrid conversion is refused

Both VITA backends receive the same passphrase override or per-mode
`KeychainManager.loadOrCreateVaultSecret` value. VITA can inherit the legacy
secret. OPERA has a separate secret. Sharing a passphrase does not make the
formats interchangeable.

* Python uses SQLite with salted scrypt and AES-256-GCM. Its sealed identity
  records hold an independent Ed25519 account, signed device keys and a
  separate Olm account pickle with its own `pickle_key_b64`. Safety numbers
  use both parties' VIDs, account public keys and device DH keys.
* Rust derives separate storage and pickle keys from the passphrase. Its
  `PersistedState` uses the Olm Ed25519 and Curve25519 keys for safety numbers
  and derives a new VID from the Olm Ed25519 key at creation. It has no
  equivalent slots for the independent Python account and device credentials.
  Re-encrypting an Olm pickle alone cannot preserve that identity.
* Rust models one peer binding and one live Olm session. There is no complete
  mapping for the hybrid relationship, pinned verification, per-device sessions,
  messages and separate VMail and memory archives. No conversion, migration
  marker or replacement Rust file is created.

## OPERA commands

The old shared boot path started IPC because automatic Rust selection was
limited to VITA. OPERA's identity and relationship commands use engine state.
Startup runs `surface`, `eco discover` and `prisma attest`, which do not launch
the live probe. `el0 probe`, `el0 refresh` and `prisma backend native` (when
live evidence is missing) can invoke `/usr/bin/python3` for
`scripts/opera_el0_native_live_probe.py`. Normal status reads cached evidence.
