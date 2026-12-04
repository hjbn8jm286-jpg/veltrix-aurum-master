# AURUM IV × VOS Confluence — C1 Acceptance

**Among billions, one connection.**

## Scope

C1：统一身份与权限边界（host-bridge）。

Baselines reused (not rebuilt):

- Aeternum `0.3.0-aeternum` / `d4fa914` — Olm default, anti-downgrade, 65 tests
- Romantica Prometheus `4ffa070` — AES-256-GCM V-Vault

Worktrees / branch: `confluence-aurum-vos`

- `~/Documents/ChatGPT/AURUM-IV-confluence`
- `~/Documents/ChatGPT/Veltrix-Romantica-confluence`

## Delivered

1. **V-ID map (metadata only)** — `VIDBridge` + Romantica `AurumIVBridge.link_communication_identity`
   - VOS `vid:local:…` ↔ AURUM `vid:aurum:…`
   - `keys_colocated=false`; private keys stay in AURUM `EncryptedClientStore`
2. **Agent/admin bind mutation denied** — Mind / V-Lens / Genesis / Forge / admin cannot link or unlink
3. **Privacy-domain hard deny** — `memory.write` / `agent.invoke` for `aurum-iv` cannot be granted
4. **V-Drive ownership** — cross-app `get_bytes` / `secure_delete` denied; global list hides `aurum-iv`
5. **V-Vault namespace prep** — `ns:aurum-iv` AAD; foreign apps cannot encrypt/decrypt that namespace
6. **Honesty** — `runtime=host-bridge`, `status=linked`, `production_clearance=false`, no Native claim

## Not claimed

- Shell native window lifecycle (C3)
- Physical dual-device (C4 / Scenario C)
- Native EL0 (C5–C6 / Scenario G)
- Independent crypto audit / Aikido

## Reproduce

```bash
cd ~/Documents/ChatGPT/AURUM-IV-confluence
python3 -m unittest tests.test_confluence_c1 -v

cd ~/Documents/ChatGPT/Veltrix-Romantica-confluence
python3 -m unittest tests.test_confluence_c1 -v
```
