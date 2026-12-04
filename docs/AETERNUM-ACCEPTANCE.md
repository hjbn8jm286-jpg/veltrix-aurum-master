# AURUM IV Aeternum 0.3.0 — Acceptance Snapshot

> Internal experimental only. Mature library ≠ full-app security audit.

## Baseline preserved

- Parent: Aurelia `v0.2.0-aurelia` / `ae77377` / 57 tests
- Branch: `aeternum-0.3.0`

## P0 crypto migration

| Item | Status |
|---|---|
| Olm default for new sessions | **Yes** when `aurum-crypto-core` present (`require_olm`) |
| Anti-downgrade | `ProtocolDowngradeError` / `ProtocolNegotiationError` — no silent legacy |
| Legacy | Explicit `allow_legacy=True` / `new_legacy_client` only |
| Independent crypto audit | **not_performed** |
| Aikido static scan | **blocked** on user login |

## P0 physical dual-device

| Item | Status |
|---|---|
| Runbook | `docs/AETERNUM-PHYSICAL-DEVICE-RUNBOOK.md` |
| Evidence script | `scripts/capture_physical_evidence.py` |
| Completed on two physical devices | **NO — user action required** |

## P1 native

| Item | Status |
|---|---|
| macOS `.app` scaffold + Keychain + Dock-capable package | `native/macos/` + `scripts/build_macos_app.sh` (unsigned) |
| iOS SwiftUI seven spaces + Keychain | `native/ios/` (not WKWebView) |
| Code signing / notarization | Prep only — no unauthorized certs/fees |
| Simulator / real iPhone install | Pending Xcode team + device |

## P1 VOS

| Item | Status |
|---|---|
| Registry stay `planned` | Yes |
| Shell live entry | Not claimed |

## Release gate (all required for anything beyond internal test)

- [x] Mature protocol default (Olm) when core built  
- [ ] Physical dual-device evidence  
- [ ] Full regression green on this branch  
- [ ] Independent crypto audit  
- [ ] Critical defects fixed  
- [ ] Key management verified (Keychain paths present; audit pending)  
