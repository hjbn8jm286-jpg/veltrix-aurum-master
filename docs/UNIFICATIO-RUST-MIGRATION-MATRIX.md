# AURUM IV — UNIFICATIO 0.7.0 Rust Unified Core Migration Matrix & Dependency Audit

- **Branch**: `unificatio-0.7.0` (derived from `v0.6.0-nativitas` / `b3513ac`)
- **Unified Crate**: `native/aurum-core` (`aurum_core v0.7.0`)
- **Multi-Platform XCFramework**: `native/xcframework/AurumCoreFFI.xcframework`
  - `macos-arm64/libaurum_core.a`
  - `ios-arm64/libaurum_core.a`
  - `ios-arm64-simulator/libaurum_core.a`
- **Production Clearance**: `false` (independent third-party cryptographic audit & physical dual-device E2E + SFrame media E2EE verification still pending)

---

## 1. Module-by-Module Migration Matrix

| Module | Rust Unified Core (`native/aurum-core`) | VOS Native EL0 (`svc_aurum.rs`) | Python Core (`aurum_iv/`) | Dual-Impl Parity | Status |
|---|---|---|---|---|---|
| `aurum-core` (unified entry & JSON-RPC / C ABI) | `src/engine.rs` + `src/ffi.rs` (`AurumEngine`, `Mutex`, `catch_unwind`) | `userspace/apps_tls/src/svc_aurum.rs` (IPC ops 1..16 + SHM) | Retained intact (`core_ipc_service.py`) | Verified (`test_unificatio_rust_core.py`) | **MIGRATED (co-existing)** |
| `aurum-crypto` (E2EE + AEAD) | `vodozemac 0.12.0` Olm Double Ratchet (`aurum-iv/2`), anti-downgrade, `aes-gcm 0.10.3`, `sha2`, `zeroize` | RFC 9180 HPKE (`X25519+HKDF-SHA256+ChaCha20Poly1305`) + Ed25519 + `VirtIO-RNG` (`vodozemac` Olm marked `BLOCKED_NO_STD_PENDING_PORT`) | Retained intact (`aurum-crypto-core` sidecar + legacy compat) | Verified (`vodozemac 0.12` Olm + anti-downgrade) | **MIGRATED (Apple/Host), HONEST-BLOCKED (VOS Olm no_std)** |
| `aurum-identity` | Ed25519 + Curve25519 + OTK generation, V-ID separation, device revocation | `VirtIO-RNG` Ed25519 + X25519 independent of V-ID login | Retained intact | Verified | **MIGRATED (co-existing)** |
| `aurum-binding` | Strict 1:1 unique binding state machine (2nd peer rejected), mutual Safety Number, unbind | Strict 1:1 unique binding (`E_BUSY` on 2nd peer), mutual Safety Number, unbind | Retained intact (SQLite unique constraint) | Verified | **MIGRATED (co-existing)** |
| `aurum-domain` | High-entropy `aurum://` domain, dual alias, permanent retirement on unbind | `aurum://<32-hex>`, alias, permanent retirement on unbind | Retained intact | Verified | **MIGRATED (co-existing)** |
| `aurum-letters` (V-Mail Private) | Private `.aurum.private` domain, CC/BCC forbidden, scheduled future letters | Cross-QEMU HPKE+Ed25519 `letter` envelopes over `svc_net`, isolated from V-Mail Public | Retained intact | Verified | **MIGRATED (co-existing)** |
| `aurum-memory` | Text-first Memory entries, categories, unrestricted personal export | Persistent MEMORIA entries in VirtIO-Blk V-Vault | Retained intact (with JPEG EXIF strip, comments, co-editing) | Core migrated; rich media/EXIF still in Python | **PARTIAL (co-existing)** |
| `aurum-book` (`LIBER MEMORIAE`) | 1-year (`31,536,000s`) gate + personal export unrestricted invariant | 1-year gate via `vos_monotonic_ns` + unrestricted export | Retained intact (ReportLab PDF + EPUB + preflight + cover/spine) | Gate migrated; print PDF/EPUB layout intentionally kept in Python | **GATE MIGRATED / LAYOUT RETAINED** |
| `aurum-storage` | AES-256-GCM encrypted state file (`AUG1` header, wrong-passphrase rejection) | V-Vault SHA256-CTR + HMAC-SHA256 (`ns:aurum-iv`) in kernel-ACL `/data/aurum/vault.bin` | Retained intact (Scrypt + AES-256-GCM SQLite) | Verified across close/reopen & cold QEMU reboot | **MIGRATED (co-existing)** |
| `aurum-transport` | Olm envelope sealing/opening + encrypted attachments (`AES-256-GCM` + `SHA-256`) | Real `svc_net` UDP over VirtIO-Net (verified zero plaintext on L2 wire) | Retained intact (TLS relay + chunked transfer + V-Federation) | Verified | **PARTIAL (network relay still in Python)** |
| `aurum-rtc` (V-Lens Media) | Extracted native Swift `VLensMediaEngine.swift` (VideoToolbox H.264 `AurumH264Encoder`/`Decoder` + 80Hz `AurumVoiceNoiseFilter` + strict 1:1 no-AI policy; `sframeE2EEVerified=false`) | Blocked pending VOS native audio/camera/WebRTC drivers | Retained intact (`VLensPrivateRTCBridge`) | VideoToolbox H.264 loopback & DSP verified in XCTest | **EXTRACTED / REMOTE SFRAME PENDING** |
| `aurum-collab` | Shared notes schema in `AurumEngine` | Not yet ported to EL0 | Retained intact (notes/calendar/todos/temp location) | Planned | **PARTIAL (Python retained)** |
| `aurum-platform` | Swift `AurumRustBridge.swift` (macOS) + `IOSRustEngine` / `AppStore.swift` (iOS + Keychain + Face ID + CallKit) | `userspace/libveltrix` Native SDK (`aurum_status`, `aurum_claim_owner`, `aurum_authorize_pid`, `aurum_call_shm`) | Retained intact | Verified on macOS ARM64, iOS Simulator ARM64, and VOS ARM64 EL0 | **MIGRATED** |

---

## 2. Honest External Runtime Dependency Audit (macOS vs iOS vs VOS)

> **Rule**: Launching outside the source repository does **NOT** equal zero external runtime dependencies. We report each runtime honestly:

1. **iOS (`native/ios/AURUMIV`) — ZERO external runtime / ZERO Python / ZERO WebKit**:
   - Statically links `AurumCoreFFI.xcframework` (`ios-arm64` / `ios-arm64-simulator`).
   - All identity, unique binding, `vodozemac 0.12` Olm encryption, V-Mail Private, Memory, and AES-256-GCM disk persistence execute natively in-process inside Rust + SwiftUI.
2. **macOS (`dist/AURUM IV.app`) — HYBRID (Zero WebKit, Direct Rust XCFramework linked + Transitional Host `python3` IPC retained)**:
   - `AURUMIV` Mach-O binary directly links `AurumCoreFFI.xcframework` (`macos-arm64`) and exposes `AurumRustBridge` (proven zero-Python in `testDirectSwiftToRustFFIVodozemacOlmZeroPython`) and `VLensMediaEngine` (VideoToolbox H.264 + DSP).
   - **Honest Disclosure**: The full desktop UI (`AurumAppStore`) still retains `CoreIPCClient` spawning `python3 -m aurum_iv.core_ipc_service` (over stdin/stdout JSON-RPC 2.0, zero localhost TCP port) so that full print-PDF `LIBER MEMORIAE` typesetting, ReportLab, EXIF stripping, chunked file transfer, and V-Federation parity are preserved without deletion during incremental migration. Therefore, the macOS `.app` bundle **currently still requires host `/usr/bin/python3` (or bundled Python) for full transitional UI features** until Phase 2 cuts over the remaining `AurumAppStore` methods to `AurumRustBridge` + native PDF/EPUB layout.
3. **VOS Native (`Veltrix-Symbiosis/Veltrix-Native`) — ZERO host Python / ZERO host bridge / TRUE ARM64 EL0**:
   - `/bin/svc_aurum` (`140 KB` ELF64) and `/bin/u_aurum` (`8.8 KB` ELF64) execute natively inside Veltrix Rust microkernel EL0 user space with zero host Python or macOS helper processes.
   - Honest status: **`native-cli`** (not `native-live`, because VOS native GUI rendering of the 4-tab UI and `no_std` port of `vodozemac` Olm Double Ratchet are still pending).
