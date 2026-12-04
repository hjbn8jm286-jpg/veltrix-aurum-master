# AURUM IV — Physical Dual-Device Acceptance Playbook (Mac ↔ iPhone / Mac ↔ Mac)

> **Honesty Guardrail**: Same-host dual processes, iOS Simulator runs, dual-QEMU runs, and local AVFoundation camera previews are **never** counted as physical dual-device acceptance. `release_gate.physical_dual_device` and `production_clearance` remain `false` until the steps below are executed on two independent physical devices with user participation and signed logs archived.

## Prerequisites

1. **Two independent physical devices** on the same LAN (or reachable TLS relay with pinned CA):
   - Device A: Apple Silicon Mac running `dist/AURUM IV.app` (macOS ARM64, `0.7.0-unificatio`).
   - Device B: Physical iPhone (iOS 16+) installed via Xcode using `native/ios/AURUMIV` (linking `AurumCoreFFI.xcframework/ios-arm64`) **with an Apple Developer signing team configured** (unsigned builds cannot install on physical iPhone).
2. **Optional TLS Relay** (on LAN host):
   ```bash
   python3 -m aurum_iv.relay_server --host 0.0.0.0 --port 8443 --tls-cert <cert.pem> --tls-key <key.pem>
   ```
   Never expose an unauthenticated or unaudited instance to the public Internet.

## User-Assisted Verification Checklist

| # | Scenario | Action on Device A (Mac) | Action on Device B (iPhone) | Expected Evidence |
|---|---|---|---|---|
| 1 | Real Identity & Keychain | Launch `AURUM IV.app`, unlock via Touch ID / Keychain | Launch iOS app, unlock via Face ID / Keychain | Distinct Ed25519 + Curve25519 bundles persisted in encrypted vaults |
| 2 | Unique 1:1 Binding & Safety Number | Generate 1-time invite + share bundle | Accept invite & complete mutual confirmation | Both devices display identical 30-char Safety Number & `aurum://` URI; 3rd device bind attempt rejected |
| 3 | Real Olm E2EE Chat | Send text, emoji, reply, edit, recall | Receive & reply | Wire capture shows only `aurum-iv/2` Olm ciphertext; zero plaintext |
| 4 | Encrypted Files & Voice | Send photo/file & voice note | Download, decrypt, verify SHA-256 | Ciphertext-only blob on relay; intact SHA-256 on device |
| 5 | V-Mail Private | Send letter & scheduled future letter via `.aurum.private` | Receive letter; confirm V-Mail Public cannot read | Isolated inbox/outbox; CC/BCC rejected |
| 6 | Memory & Export | Publish text/photo Memory; test personal export | Verify Memory & 1-year `LIBER MEMORIAE` lock | Book generator locked (<365d); personal export always succeeds |
| 7 | Device Revocation & Reconnect | Revoke a secondary test device; toggle Wi-Fi off/on | Verify revoked device rejected & offline queue catches up | Zero message loss after network recovery |
| 8 | Real 1:1 A/V Call & Screen Share | Initiate 1:1 call + screen share via V-Lens VideoToolbox H.264 / WebRTC | Answer via CallKit; confirm bidirectional audio & video | Real remote audio/video frames rendered; AI listening/recording disabled; record SFrame E2EE status honestly |

## Archiving Physical Evidence

Save screenshots, wire-capture PCAP/hex proof, and device logs under `reports/physical-dual-device-YYYYMMDD/` before proposing any update to `release_gate.physical_dual_device`.
