# AURUM IV Confluence 0.4.0 — Acceptance (partial)

**Among billions, one connection.**

## Version

- AURUM: `0.4.0-confluence` on `confluence-aurum-vos`
- Baseline crypto: Aeternum `0.3.0-aeternum` / `d4fa914` (Olm default, anti-downgrade)
- Romantica host: Prometheus `4ffa070` + Confluence bridge patches

## Pass

| Gate | Result |
|---|---|
| C1 identity + permission boundary | **PASS** |
| C2 vault namespace + blind network policy | **PASS (partial)** — transport contract only |
| C3 Shell host-bridge lifecycle | **PASS (partial)** — process lifecycle; not native compositor |
| AURUM unittest | **72/72 OK** (`reports/test-run-confluence.txt`) |
| Romantica C1 + SDK + R3 | **24/24 OK** |
| runtime honesty | `host-bridge` |
| registry status | `linked` (not `live`, not `veltrix-native`) |
| private plaintext in SHARED | none |

## Fail / blocked

| Gate | Status |
|---|---|
| C4 physical dual-device | **blocked** — needs second physical device |
| C5 Native userspace CLI | matrix written; **not implemented** |
| C6 Native GUI | **blocked** on C5 + compositor |
| Scenario G | **not run** |
| Independent crypto audit | `not_performed` |
| Aikido | needs user login — no scan conclusion this session |

## Reproduce

```bash
# crypto-core (worktree does not inherit gitignored target/)
ln -sf ~/Documents/ChatGPT/AURUM-IV/native/crypto-core/target/release/aurum-crypto-core \
  ~/Documents/ChatGPT/AURUM-IV-confluence/native/bin/aurum-crypto-core

cd ~/Documents/ChatGPT/AURUM-IV-confluence
python3 -m unittest discover -s tests -v

cd ~/Documents/ChatGPT/Veltrix-Romantica-confluence
python3 -m unittest tests.test_confluence_c1 tests.test_sdk tests.test_prometheus_r3 -v
```
