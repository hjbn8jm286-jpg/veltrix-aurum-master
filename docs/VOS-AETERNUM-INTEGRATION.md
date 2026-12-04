# VOS / Romantica integration — Aeternum

## Registry audit (carry-forward)

- Branch: `aurum-iv-registration` @ `cc3e285` (Romantica)
- Manifest status remains **`planned`** until Shell embedding is real
- Vocabulary: only `live|linked|planned` — do **not** mark `live` early

## Aeternum work

1. Safe merge of registry entry without touching unrelated Romantica apps  
2. V-Package metadata: id `aurum-iv`, runtime honesty `host-bridge` vs future `veltrix-native`  
3. Permissions: vault/drive/event only; forbid `memory.write` / `agent.invoke` for private chat  
4. Shell launcher entry points to macOS `.app` / iOS app — not a raw terminal demo  
5. Private plaintext must never enter SHARED.md / V-Memory / AI bus by default  

## Boundary

`host-bridge` = runs on macOS/iOS host with Veltrix bridge APIs.  
`veltrix-native` = future VOS userland package. Distinct in manifest `runtime` field.
