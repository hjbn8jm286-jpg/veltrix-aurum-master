# AURUM IV Aurelia 0.2 — Session Crypto Threat Model (complete for current impls)

## Assets

1. Message / letter / memory / capsule / attachment plaintext
2. Long-term identity keys (account Ed25519; Olm Curve25519/Ed25519 identity)
3. One-time prekeys / Olm OTKs
4. Ratchet / Olm session state (pickles)
5. Local vault passphrase and backup passphrase
6. Binding relationship exclusivity (1 V-ID ↔ 1 V-ID)

## Adversaries

| Adversary | Capabilities | Out of scope / notes |
|---|---|---|
| Honest-but-curious relay | Sees all ciphertext, metadata, timing, IPs | Must not learn plaintext |
| Network MITM on LAN/WAN | Can modify TLS if not authenticated; can drop/reorder packets | TLS + cert pin mitigates transport MITM; E2EE mitigates content MITM |
| Malicious peer | Can send hostile MIME, huge blobs, malformed Olm | UI/relay limits; crypto must fail closed |
| Malicious relay substituting prekey bundles | Swap SPK/OTK/identity | Signature / identity binding must detect (legacy); Olm identity key mismatch on inbound |
| Compromised endpoint malware | Reads process memory / unlocked vault | `hardware_hsm=false`; host-bridge trust boundary |
| Lost device attacker | Has device storage | Passphrase + remote revoke |

## Trust boundaries

- **E2EE boundary**: plaintext exists only inside client process after vault unlock
- **Relay boundary**: ciphertext envelopes + metadata only
- **TLS boundary**: protects client↔relay hop only
- **Shared memory boundary**: hard-deny `memory.write` / Notion / third-party AI

## Threats and controls

| ID | Threat | Control (legacy) | Control (Olm) | Residual |
|---|---|---|---|---|
| T1 | Relay reads content | AES-GCM ratchet | Olm encrypt | Metadata visible |
| T2 | Replay envelope | msg_id + slots | Olm MAC/counters + relay msg_id | — |
| T3 | Tamper ciphertext | AAD+GCM | Olm MAC | — |
| T4 | Prekey burn DoS | restore OPK on auth fail | vodozemac removes OTK only after successful inbound | Exhaustion if many bad first messages with valid structure — rate-limit TBD |
| T5 | Concurrent second bind | SQLite UNIQUE | same (app-layer) | Multi-account human limit |
| T6 | CSRF local UI | Host/Origin/JSON | same | Local process can still call loopback |
| T7 | Hostile attachment XSS | MIME allowlist | same | — |
| T8 | Backup oracle / cost DoS | scrypt bounds | same | — |
| T9 | Downgrade to plaintext HTTP | Aurelia demos prefer HTTPS | same | Misconfiguration risk |
| T10 | Composition bugs in DIY ratchet | fuzz + 46 regression tests | **prefer vodozemac** | Olm client path wired (`prefer_olm=True`); default still legacy for regressions |

## Acceptance of residual risk (internal experimental)

Aurelia 0.2 remains `production_clearance=false`, `independent_audit=not_performed`, `internal_experimental_only=true`.
