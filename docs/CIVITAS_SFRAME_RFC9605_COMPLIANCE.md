# CIVITAS 第十一章：RFC 9605 SFrame 标准逐项复核与互操作符合性报告

- **审计对象**: `Veltrix-AURUM-Master/native/macos/AURUMIV/Sources/AURUMCore/VLensMediaEngine.swift` (`AurumSFrameCipher`)
- **独立参考实现**: `Veltrix-AURUM-Master/scripts/test_rfc9605_independent_interop.py`（Python `cryptography` / OpenSSL 独立从 RFC 9605 原文实现）
- **当前状态**: **核心协议层（0x0005 / HKDF-SHA512 / Header / Nonce / AAD / AES-256-GCM）已通过独立跨实现逐字节 100% 互操作验收；媒体帧封装层（1 字节 `MediaKind` 应用前导）明确区分于裸 RFC 9605 载荷。`production_clearance=false`。**

---

## 1. 本次专项复核发现并修复的真实规范偏差

在逐项核对 RFC 9605 原文时，**发现并立即修复了 CONCORDIA 基线中的两处真实标准偏差**：

1. **密码套件编号偏差（高危互操作缺陷，已修复）**
   - **旧代码 (`26c1177`)**：将 `AES_256_GCM_SHA512_128` 误标为 `rfc9605CipherSuiteId = 0x0003`。
   - **RFC 9605 Section 4.5.1 (Table 1) 标准规定**：`0x0003` 是 `AES_128_CTR_HMAC_SHA256_32`，而 **`AES_256_GCM_SHA512_128` 的正式 IANA/RFC 编号为 `0x0005`**。
   - **修复**：已更正为 `0x0005`（直接影响 HKDF-Expand 的 `label || BE64(KID) || BE16(0x0005)` 派生字节）。

2. **扩展头非最小编码校验缺失（已修复）**
   - **旧代码**：解码 `X=1` 或 `S=1` 的大端变长字段时未拒绝含前导 `0x00` 字节或数值 `< 8` 的非规范编码。
   - **RFC 9605 Section 4.2 规定**：KID 与 CTR 必须使用最小长度大端表示。
   - **修复**：在 `decodeRFC9605Header` 中强制拒绝前导 `0x00` 以及扩展字段值 `< 8` 的非法报文；并新增独立标准原始帧接口 `sealRawRFC9605` / `openRawRFC9605`（支持 `counter=0` 及任意外部 `metadata` AAD）。

---

## 2. RFC 9605 逐项核对表

| RFC 9605 条款 | 核查内容 | 实现状态 | 验证方法 |
|---|---|---|---|
| §4.5.1 Table 1 密码套件编号 | `0x0005` = `AES_256_GCM_SHA512_128` (`Nk=32, Nn=12, Nt=16`) | **符合（已修复）** | Swift XCTest + Python/OpenSSL 交叉比对 |
| §4.3 密钥派生 | `PRK = HKDF-Extract(salt="", IKM=base_key)`；`key = HKDF-Expand(PRK, "SFrame 1.0 Secret key " \|\| u64_be(KID) \|\| u16_be(0x0005), 32)`；`salt = HKDF-Expand(PRK, "SFrame 1.0 Secret salt " \|\| u64_be(KID) \|\| u16_be(0x0005), 12)` | **符合** | 独立 Python HMAC-SHA512 HKDF 逐字节一致 |
| §4.2 Header 编码 | Config Byte `X(7) \| K/KLEN(6..4) \| S(3) \| C/CLEN(2..0)` + 最小变长 KID/CTR | **符合（已加固非最小拒绝）** | 短格式 `0x35`、扩展格式 `0x9A 12 34 01 02 03`、非法 `0x80 03`/`0x90 00 10` 全拒 |
| §4.2 Counter / Key ID | 64-bit 无符号大端最小编码；`sealRaw` 支持 `CTR=0`，实时会话采用严格单调递增防重放 | **符合** | 单元与重启持久化测试 |
| §4.4 Nonce 派生 | `nonce = salt XOR (0x00000000 \|\| u64_be(CTR))`（12 字节） | **符合** | 跨实现密文一致 |
| §4.4 AAD | `AAD = SFrameHeader \|\| metadata` | **符合** | 篡改 `metadata` 导致 Tag 校验失败硬拒绝 |
| §4.4 Authentication Tag | AES-256-GCM 128-bit (16 字节) 认证标签位于密文末尾 | **符合** | 篡改密文/头/标签均硬拒绝 |
| 双向密钥隔离 | 发送方向与接收方向使用独立 `KID` 与独立 `base_key` | **符合** | `NativitasNativeTests` 实测跨方向密钥隔离 |
| 密钥轮换与设备身份绑定 | `rotateKey` 切换新 `KID` + 绑定设备指纹与单调计数器持久化（防重启计数器回绕） | **符合** | `NativitasNativeTests` 重启恢复后计数器严格递增 |
| 异常网络输入 & 防重放 | 乱序滑窗 + 重放硬拦截 + 截断帧/非法头安全拒绝 | **符合** | `testRealBidirectionalUDPMediaTransportWithSFrameE2EE` |

---

## 3. 独立参考实现逐字节互操作证据

执行 `python3 scripts/test_rfc9605_independent_interop.py`：
- 测试参数：`suite = 0x0005`, `base_key = 000102...1f`, `KID = 0x1234`, `CTR = 0`, `plaintext = "RFC9605-CIVITAS-VECTOR-AES256GCM-SHA512"`, `metadata = "aurum-aad-meta"`
- Header：`901234`
- **Python (OpenSSL AESGCM + 独立 HKDF-SHA512)** 输出：
  `9012343309ba147cff075c793039588e0987b3062c2ad562e3e67e5a8938df27ac180349ca1b012c5d1dbce7d3ec235a558b88fa6a00575aced9`
- **Swift (Apple CryptoKit `AurumSFrameCipher.sealRawRFC9605`)** 输出：
  `9012343309ba147cff075c793039588e0987b3062c2ad562e3e67e5a8938df27ac180349ca1b012c5d1dbce7d3ec235a558b88fa6a00575aced9`
- **比对结果**：**100% 逐字节完全一致，双向交叉解密成功**。

---

## 4. 诚实边界声明

- 业务通话通路 `seal(payload:kind:)` 在加密明文首字节前置了 1 字节应用层 `MediaKind`（用于区分音频/视频/控制帧）；裸外部 SFrame 终端互操作须使用 `sealRawRFC9605` / `openRawRFC9605` 或协商同等载荷封装格式。
- 尚未接入第三方开源 C++/Rust SFrame 库（如 `sframe-rs` / `mls-rs`）及多方 SFU 压力测试，**继续维持 `production_clearance=false`**。
