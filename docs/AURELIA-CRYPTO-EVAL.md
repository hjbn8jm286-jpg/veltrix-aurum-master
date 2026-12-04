# AURUM IV Aurelia 0.2 — Cryptographic Implementation Evaluation

> **Internal experimental.** Static scanning ≠ independent cryptographic audit.
> Decision date: 2026-12-04. Evidence is local; do not treat as production clearance.

## 1. Decision summary

| Option | License | Maturity | VOS / host fit | Decision |
|---|---|---|---|---|
| **Matrix `vodozemac` 0.12 (Olm)** | **Apache-2.0** | Production Matrix E2EE; Rust rewrite of libolm after known libolm side-channel issues; active (pushed 2026-12-02) | Fits: `no_std`-friendly Rust crate; sidecar pattern already used by Veltrix Federation vault-sidecar | **Preferred session crypto for Aurelia 0.2** |
| Signal `libsignal` | **AGPL-3.0** | Official Signal Protocol reference | AGPL contagion incompatible with current project licensing posture; no official Python bindings; Signal states external use unsupported | **Rejected for 0.2** (revisit only with explicit AGPL acceptance) |
| OpenMLS | MIT | IETF MLS (groups) | Already in Federation vault-sidecar | **Not for 1:1** (no groups in AURUM IV) |
| Hand-rolled X3DH + Double Ratchet over `cryptography` (0.1.0) | Apache-2.0 / BSD (primitives) | Primitives audited; **composition not independently audited** | Works on host-bridge | **Retained as `aurum-iv/1` regression backend** with expanded fuzz/state tests; **not** the preferred path going forward |

**Static SAST (Aikido) and independent crypto audit are not substitutes.** Aikido was still unavailable this session (`AIKIDO_API_KEY` unset / login required). Independent audit status remains `not_performed`.

## 2. Why not keep only the 0.1 composition?

0.1 correctly used audited *primitives* and a published protocol design (Signal X3DH + Double Ratchet). That still leaves:

- Risk of subtle state-machine / AAD / skip-key / OPK lifecycle bugs in *our* composition
- No third-party review of the composition
- Harder cross-language reuse for future iOS / VOS native cores

Aurelia therefore **prefers a maintained protocol implementation** (Olm via vodozemac) for session ratcheting, while keeping AURUM-specific identity, unique binding, relay auth, and Quiet Space rules.

## 3. What shipped in 0.2 for the preferred path

- Rust crate `native/crypto-core` (`aurum-crypto-core`) wrapping vodozemac Olm:
  account create, OTK publish, outbound/inbound session, encrypt/decrypt, encrypted pickles
- Python bridge `aurum_iv/crypto/vodozemac_bridge.py`
- Binary artifact path: `native/bin/aurum-crypto-core` (build: `cargo build --release -p aurum_crypto_core`)
- Self-test: `olm_roundtrip_selftest()` + unit tests (tamper rejection)

Olm is a Double Ratchet closely related to Signal’s; it is **not wire-compatible** with Signal or with `aurum-iv/1` envelopes. Protocol id for Olm envelopes: `aurum-iv/2`.

## 4. Lifecycle checklist (Olm + legacy)

| Concern | vodozemac Olm | Legacy `aurum-iv/1` |
|---|---|---|
| RNG | RustCrypto / OS via vodozemac | `os.urandom` / OpenSSL via `cryptography` |
| Prekey consume | `create_inbound_session` removes OTK | OPK pop + restore-on-auth-failure (0.1 fix) |
| Forward secrecy | Olm ratchet (message keys erased) | Double Ratchet mk never stored post-use |
| Out-of-order | Olm skip window | `MAX_SKIP=256` + skipped mk map |
| Session restore | Encrypted pickle (caller key) | Encrypted local vault JSON |
| Device revoke | Application/relay (unchanged) | Same |
| Replay | Olm MAC + ratchet counters; relay msg_id | seen msg_id + consumed slots + chain counters |

## 5. Explicit non-claims

- vodozemac adoption **does not** equal an independent audit of AURUM IV
- TLS on the relay **does not** equal E2EE
- Same-host dual clients **do not** equal physical cross-device acceptance
- AGPL libsignal was evaluated and **not** adopted
