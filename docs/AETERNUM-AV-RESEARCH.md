# P2 — Encrypted voice/video research (post core-comms acceptance)

**Status:** research only. Not scheduled until physical dual-device + Olm-default gates pass.

## Hard rule

Transport encryption (DTLS/SRTP inside ordinary WebRTC) is **not** automatically end-to-end encryption across all architectures. Any A/V claim must state:

- who holds media keys
- whether the relay/SFU can decrypt
- whether insertable streams / application E2EE is used

## Candidates (license + 1:1 fit)

| Stack | License | Notes |
|---|---|---|
| WebRTC Insertable Streams + Olm/SFrame | Varies | Browser/native; keys from existing Olm session |
| LiveKit E2EE (SFrame) | Apache-2.0 | SFU; verify key distribution model before claiming E2EE |
| Matrix Element Call / waterfall | Apache-2.0 family | Aligns with vodozemac ecosystem |
| Custom SRTP + Double Ratchet media keys | N/A | High risk — avoid DIY |

## Product constraints

- Strict 1:1 only — no group calls
- No stranger matching
- Notification previews must not leak call metadata beyond “Incoming call”

## Next engineering gate

Do not implement media paths until `docs/AETERNUM-ACCEPTANCE.md` marks physical dual-device evidence `PASS`.
