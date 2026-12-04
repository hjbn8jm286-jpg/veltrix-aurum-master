# AURUM IV Aurelia — VOS / Romantica Integration Report

## Romantica registry branch audit

| Item | Value |
|---|---|
| Branch | `aurum-iv-registration` |
| Commit | `cc3e285` |
| Base | `phase-r2-romantica-apps` (`4ccd128`) |
| Change | Replace planned `resonance` entry with `aurum-iv` |
| App count | Still **19** (V-Package invariant) |
| Status field | **`planned`** (V-Package allows only `live` / `linked` / `planned`) |
| Release stage | `release_stage` / notes indicate standalone Alpha exists; Shell embed not done |
| Romantica tests | **22/22 PASS** on that branch at creation time |
| Working tree | Original `phase-r2-romantica-apps` working tree left clean |

**Safe merge posture:** merge `aurum-iv-registration` into Romantica when ready; do **not** set status to `live` until Shell launcher integration exists.

## AURUM IV side (this repo)

- Standalone manifest: `manifests/aurum-iv.manifest.json` (`0.2.0-aurelia`, status `planned`)
- SDK bridge hard-denies private chat → V-Memory / SHARED.md / Notion / third-party AI
- Theme tokens align with classical gold / obsidian / ivory
- No private brand meaning in public metadata

## Not done in Aurelia 0.2 (honest)

- Full in-Shell window hosting of AURUM IV
- VOS Native EL0 migration
- iOS installable IPA
- Notarized macOS .app (current: `native/macos/run_aurelia_macos.py` host-bridge shell)
