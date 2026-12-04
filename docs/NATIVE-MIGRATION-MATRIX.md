# AURUM IV — Veltrix Native Kernel Migration Dependency Matrix (Chapter 18)

- **Audited Veltrix-Native Commit**: `ef188be` (`/Users/dangzihao/Veltrix-Phase7/Veltrix-Native`)
- **Current AURUM IV Runtime Status**: `host-bridge` (macOS native SwiftUI shell + Python/Rust core). Never misrepresented as `veltrix-native`.
- **Target Migration**: Standalone EL0 user-space execution on Veltrix self-developed Rust ARM64 microkernel (QEMU ARM64 first).

## 1. Native Capability Dependency Matrix

| # | Capability | Native Status | Real Evidence in `Veltrix-Native` (`ef188be`) | Blocker / Gap for AURUM IV |
|---|---|---|---|---|
| 1 | ARM64 User-Space (EL0 Isolation) | **已支持** | `crates/vmm`, `crates/exception`, `crates/sched`, `kernel/src/foundation_tests.rs` | None for CLI core |
| 2 | ELF Loading | **已支持** | `crates/elf`, `userspace/` | Need static `aarch64-unknown-none` / VOS ABI build target for `aurum-crypto-core` |
| 3 | IPC & Capability Permissions | **已支持** | `crates/syscall`, `crates/abi`, `crates/nexus` | Need AURUM IV private-domain capability token definitions in `V-Permission` |
| 4 | Shared Memory (VSHM) | **已支持** | `VSHM_NETWORK_TRANSPORT.md`, `crates/vmm` | None |
| 5 | Block Storage / File System | **部分支持** | `crates/virtio` (VirtIO-Blk recovery fixed in `0377938`) | Need encrypted SQLite / embedded KV store port for EL0 |
| 6 | Network Driver & TCP/IP | **已支持** | `NETWORK_FOUNDATION_REPORT.md`, `TCP_IMPLEMENTATION.md`, `SOCKET_LIFECYCLE.md` | Needs sustained load testing for chunked large file uploads |
| 7 | TLS 1.3 | **已支持** | `crates/tls`, `TLS_EVALUATION_AND_REPORT.md`, `0377938` | None for relay/federation transport |
| 8 | System Clock | **已支持** | `crates/timer` | Needs authenticated network time / attestation sync for LIBER MEMORIAE 1-year check |
| 9 | Cryptographic RNG | **已支持** | `crates/rng` (VirtIO-RNG) | Must verify `getrandom` backend binding for `no_std`/EL0 `vodozemac` |
| 10 | Crypto Runtime (Olm + AES-256-GCM) | **部分支持** | `aurum-crypto-core` is already Rust (`vodozemac 0.12`, Apache-2.0) | Needs `no_std` + `alloc` target compilation against VOS EL0 libc/syscall shim |
| 11 | V-Federation Ciphertext Routing | **已支持** | `crates/federation-sdk`, `VOS_FEDERATION_COMPATIBILITY.md`, `0377938` | Wire format already matches `aurum_iv/federation_adapter.py` (`vf-pulse/0.1` + `vf-federation/0.1`) |
| 12 | Graphics Compositor & Font Rendering | **未支持** | Console/UART + VirtIO headless QEMU verified; no native high-DPI window compositor + CJK font engine yet | **阻塞项** for Step 8 (Native GUI) |
| 13 | Input Devices (Keyboard/Mouse/Touch) | **部分支持** | UART / VirtIO input primitives | Needs full IME / CJK input pipeline for Step 8 |
| 14 | Audio & Video Hardware Devices | **未支持** | No VirtIO-Sound / camera capture pipeline in `Veltrix-Native` | **阻塞项** for Step 10 (Native A/V calls) |
| 15 | Package Loader (`V-Package`) & Runtime | **部分支持** | `sdk/`, `manifests/aurum-iv.manifest.json` schema aligned | Signed package installer & rollback manager in EL0 pending |

## 2. Staged Migration Roadmap (Chapter 18.3)

1. **Step 1 — Portable Crypto Core (`planned` / ready to start)**: Cross-compile Rust `native/aurum-crypto-core` (`vodozemac` + `aes-gcm` + `ed25519`) to ARM64 VOS EL0 target using `crates/rng`.
2. **Step 2 — Identity & Device Interface (`planned`)**: Bind `VIDBridge` & independent AURUM identity keypair over `crates/nexus` IPC.
3. **Step 3 — Native Storage Adapter (`planned`)**: Encrypted log-structured / KV store over VirtIO-Blk with per-relationship namespace isolation.
4. **Step 4 — Native Transport (`planned`)**: Relay & chunked attachment client over `crates/tls` + VOS TCP sockets.
5. **Step 5 — V-Federation Blind Routing (`ready — wire parity verified`)**: Reuse `crates/federation-sdk` directly with `vf-pulse/0.1` + `vf-federation/0.1` private-hidden treaty envelopes.
6. **Step 6 — Native EL0 CLI E2EE Client (`planned`)**: First QEMU ARM64 verifiable milestone (two EL0 processes exchanging real Olm ciphertext).
7. **Step 7 — Native V-Mail Private (`planned`)**: Integrate with `VMAIL_NETWORK_INTEGRATION.md` isolated private namespace.
8. **Step 8 — Native GUI (`blocked` on Compositor + CJK Fonts)**: Port 4-tab layout (`Chat / Letters / Memory / Me`).
9. **Step 9 — Native Memory Archive (`blocked` on Steps 3 & 8)**.
10. **Step 10 — Native A/V & LIBER MEMORIAE Print Exporter (`blocked` on Audio/Video devices & native PDF rasterizer)**.
