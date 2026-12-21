# AURUM IV · Aeternum (`0.3.0-aeternum`)

[Studio · macOS 双语纪念册制作工具](Studio/README.md) — 用本地照片和两段中英寄语导出四页 PDF。

> **Among billions, one connection.**  
> **亿万人海，唯一连接。**

Internal experimental. **Not production-cleared.** Static scans ≠ crypto audits. Mature libraries ≠ full-app audit.

## Baseline

Accepted Aurelia `v0.2.0-aurelia` @ `ae77377` (57/57). This branch: `aeternum-0.3.0`.

## What is new in Aeternum 0.3

- **Olm is the default** for new sessions when `aurum-crypto-core` is present (`require_olm`, wire `aurum-iv/2`).
- **Anti-downgrade:** attackers cannot silently force legacy `aurum-iv/1`.
- Legacy only via explicit `allow_legacy` / test harness `new_legacy_client`.
- Physical dual-device **runbook + evidence scripts** (second physical device required — not forged).
- **macOS `.app` scaffold** (native window/menu/Dock/Keychain path) — unsigned.
- **iOS SwiftUI scaffold** for seven spaces + Keychain (not a web wrapper).
- VOS/Romantica status remains **`planned`**.

## Quick start

Use Python 3.13 in a virtual environment and Rust stable. The host suite uses
Pillow to render books and pypdf to check the exported files. The optional
Apple XCFramework checks require full Xcode and `scripts/build_aurum_xcframework.sh`.

For a Mac-only build, `scripts/build_macos_app.sh` uses the installed
`AurumCoreFFI.xcframework` when available. Otherwise it builds the locked Rust
library for the host and links `native/aurum-core/target/release/libaurum_core.a`
with the same C headers. This path requires the macOS Command Line Tools and
does not produce iOS or simulator slices.

```bash
python3.13 -m venv .venv
source .venv/bin/activate
python3 -m pip install -r requirements-test.txt
cargo build --locked --release --manifest-path native/crypto-core/Cargo.toml
cargo build --locked --release --manifest-path native/aurum-core/Cargo.toml
mkdir -p native/bin && cp native/crypto-core/target/release/aurum-crypto-core native/bin/

python3 -m unittest discover -s tests -v

# With Xcode, keep this virtual environment active for the macOS IPC tests.
swift test --package-path native/macos/AURUMIV

# Unsigned macOS app bundle (no notarization)
bash scripts/build_macos_app.sh

# LAN TLS host — then peer on a SECOND PHYSICAL DEVICE
python3 scripts/run_lan_tls_demo.py --bind 0.0.0.0 --port 8790
```

## Docs

- `docs/AETERNUM-ACCEPTANCE.md`
- `docs/AETERNUM-PHYSICAL-DEVICE-RUNBOOK.md`
- `docs/AETERNUM-AV-RESEARCH.md`
- `docs/AURELIA-CRYPTO-EVAL.md` / `docs/AURELIA-THREAT-MODEL.md`

## Honest blockers

- Physical dual-device evidence: needs your second device  
- Aikido: needs login / `AIKIDO_API_KEY`  
- Independent crypto audit: not performed  
- Signing/notarization/fees: not authorized  
