# AURUM IV iOS (Aeternum)

SwiftUI native client scaffold — **not** a WKWebView shell.

## Status

- Seven spaces UI (Messages / Letters / Memories / Constellation / Time Capsule / Quiet / Sovereign)
- Keychain-backed device id
- Notification privacy default: hide message bodies (Quiet Space toggle)
- Protocol/crypto: reuses `aurum-crypto-core` (vodozemac Olm) via a forthcoming `ProtocolClient` + LAN TLS relay

## Simulator

1. Open / create an iOS App target in Xcode that depends on `native/ios/AURUMIV` package.
2. Use `AURUMIVRootScene` as the app scene.
3. Run on iPhone simulator.
4. Point Sovereign Connection at the Mac TLS relay (`docs/AETERNUM-PHYSICAL-DEVICE-RUNBOOK.md`).

Real iPhone install requires your signing team — not configured here (no unauthorized certs / fees).
