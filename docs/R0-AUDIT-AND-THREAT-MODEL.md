# AURUM IV — R0 前置工程审计与威胁模型

> **Among billions, one connection.**  
> **亿万人海，唯一连接。**

- **版本**：`0.1.0-alpha`
- **审计日期**：2026-12-04
- **工程定位**：Veltrix Romantica 原生严格单对单端到端加密私人通信应用（由原计划名 `Resonance` 正式更名为 **AURUM IV**）。
- **独立工程路径**：`~/Documents/ChatGPT/AURUM-IV`（独立 Git 仓库与分支，未修改 MedCore、Veltrix-Native、veltrix-federation、Veltrix-Romantica 未提交代码、ScreenLens/V-Lens 或宿主机系统配置）。

---

## 1. 前置工程审计结果（基于本地真实核查）

| 既有系统 | 本地路径 | 当前真实状态 | AURUM IV 复用与隔离策略 |
|---|---|---|---|
| **Veltrix Native (VOS)** | `~/Documents/ChatGPT/Veltrix-Native*` | `v0.0.5-foundation`、`v0.1.0-awakening-alpha`、`net-foundation-0.1` (`82fb6a0`)、`smp-experimental`；ARM64 QEMU HVF 虚拟硬件实测通过，尚无原生 GPU/窗口合成器与 TLS 栈。 | 0.1.0 Alpha 诚实声明 `runtime: "host-bridge"`，严格通过统一平台/SDK 抽象层解耦，待 VOS 具备完整 TLS/图形/持久加密存储后于 **R5** 迁移至原生内核。 |
| **Veltrix Federation** | `~/Documents/ChatGPT/veltrix-federation` | `phase6-treaty` (`1662d66`)；含 Identity 0.1.0 (Ed25519)、Vault 0.1.0 (Rust HPKE+OpenMLS Sidecar)、Pulse 0.1.1 (WebSocket)；98/98 单测通过；`hardware_hsm=false`，`audit_status=not_performed`，`production_clearance=false`。 | 复用其 Ed25519 身份指纹、零知识中继与「控制面绝不持私钥 / 绝不自证生产安全」的安全哲学；AURUM IV 控制面与协议完全兼容 `veltrix_identity` Ed25519 签名格式，不复制或修改其代码树。 |
| **V-Mail** | `~/Documents/ChatGPT/Veltrix-Native-vmail*` | `LOCAL_SEALED` 离线本机密封信封；网络加密与 SMTP/HPKE 仅预留 `E_NOSYS`。 | 不复用其本机对称密封方案做网络端到端通信；AURUM IV 采用独立成熟的 Signal X3DH + Double Ratchet 端到端协议。 |
| **Veltrix Romantica & SDK** | `~/Documents/ChatGPT/Veltrix-Romantica` | `phase-r1-foundation`（存在其他会话未提交的 13 项 SDK 服务、Shell 8780 端口运行中及 `manifests/registry.json`）。 | **绝不覆盖其未提交代码**。AURUM IV 提供标准 `veltrix-manifest-v1` 清单（`manifests/aurum-iv.manifest.json`）及 `aurum_iv/sdk_bridge.py` 适配层对接 V-ID / V-Vault / V-Drive / V-Federation / V-Permission / V-Theme / V-Package，同时强制阻断私人聊天写入 V-Memory。 |
| **Veltrix Bridge / Memory Hub** | `~/Veltrix-Workspace/runtime/` | 38 工具 MCP、FTS5 共享记忆、`SHARED.md`、指挥台 `127.0.0.1:8765`。 | 仅在开发交接时向 `SHARED.md` 写入工程状态摘要；**严禁** AURUM IV 运行时将任何私人聊天、密钥、书信、回忆或元数据写入 `V-Memory`、`SHARED.md`、Notion 或外部 AI API。 |
| **MedCore / V-Lens / VTX** | `~/Documents/ChatGPT/MedCore`, `ScreenLens`, `Veltrix-Native-vtx` | 独立业务工程。 | **零修改**，严格隔离。 |

---

## 2. 端到端加密协议选型与许可证评估

| 候选协议 / 组件 | 密码学成熟度 | 许可证 | 技术兼容性与评估结论 |
|---|---|---|---|
| **Signal Protocol (X3DH + Double Ratchet)** over OpenSSL / Python `cryptography 50.0.2` | 经学术界与全球大规模生产验证（X25519, Ed25519, HKDF-SHA256, HMAC-SHA256, AES-256-GCM）。 | `cryptography` 为 **Apache-2.0 / BSD-3-Clause**（商业与闭源/开源均友好）。 | **采用（0.1.0 Alpha 核心协议）**。全部底层密码原语 100% 来自公开审计的 OpenSSL / `cryptography 50.0.2`，零自研加密算法；原生支持异步离线建链、每条消息前向保密、DH 棘轮后向恢复（密钥轮换）、乱序容忍与防重放。 |
| `libsignal` (Signal 官方 Rust 库) | 工业级参考实现。 | **AGPL-3.0**（强传染性网络开源许可）。 | 需引入 Rust FFI / Swift / JNI 绑定并评估 AGPL-3.0 合规约束；作为后续跨平台独立密码核心评估候选，0.1.0 Alpha 暂不强绑 AGPL-3.0。 |
| **OpenMLS (RFC 9420)** | 经 IETF 标准化，已在 `veltrix-federation/vault-sidecar` 中引入。 | **MIT** | 设计目标是动态群组（TreeKEM）；AURUM IV 为严格 1:1 通信，无群聊需求。OpenMLS 留作 Veltrix Federation 跨节点组通信使用，不强塞进 1:1 场景。 |
| **纯 TLS 传输加密** | 仅保护客户端到服务器链路。 | — | **严禁冒充端到端加密**。服务器仍可看到明文；TLS 仅作为外层传输安全，绝不替代应用层 E2EE。 |

---

## 3. 威胁模型（Threat Model）

### 3.1 保护目标（Assets）
1. **私人通信内容**：文字、图片、语音、文件、书信（Letters）、共同回忆（Memories）、时间胶囊（Time Capsule）正文与附件明文。
2. **唯一绑定不变量**：任一 `V-ID` 在任意时刻最多拥有 1 个有效 `active_bindings` 记录。
3. **身份与会话密钥**：设备 Ed25519 身份私钥、X25519 身份私钥、Signed PreKey 私钥、One-Time PreKey 私钥、Double Ratchet 链密钥与本地加密库主密钥。
4. **关系隔离边界**：旧关系的私人数据与会话密钥不得泄露或迁移到解除绑定后的新关系。

### 3.2 攻击者模型与防护矩阵

| 威胁场景 | 攻击者能力 | AURUM IV 防护措施 |
|---|---|---|
| **好奇或被入侵的中继服务器（Honest-but-Curious / Compromised Relay）** | 读取服务端数据库、抓取全部中继密文信封与加密附件 blob。 | 服务器仅存公钥包、密文信封与密文附件；不持有任何私钥或会话密钥；无法解密消息正文、书信、回忆、附件文件名或内容。 |
| **中间人攻击（MITM / 密钥替换）** | 篡改公钥包、注入伪造设备公钥。 | 每次 X3DH 校验 `Ed25519` 对 `IK_dh` 和 `SPK` 的签名；双方提供 60 位确定性 **Safety Number** 与可扫码 QR 码进行带外核验；对端身份/设备密钥变更时强制触发安全告警。 |
| **消息篡改与伪造** | 修改密文、消息头、发送者字段或 `relationship_id`。 | 每条消息使用 **AES-256-GCM**，将 `protocol_version`, `relationship_id`, `sender_vid`, `sender_device_id`, `recipient_vid`, `recipient_device_id`, `dh_pub`, `pn`, `n`, `msg_id` 全部绑定为 **AAD**；任何字节篡改均导致认证标签校验失败并拒绝。 |
| **重放攻击（Replay）** | 重复投递已截获的历史密文信封。 | 客户端维护已消费 `msg_id` 集合 + Double Ratchet 单调计数器 `(dh_pub, n)` + 立即销毁已用消息密钥；任何重放密文均被确定性拒绝。 |
| **并发竞争绑定（Race Condition 1:N）** | 并发提交多个绑定确认请求企图建立一对多关系。 | 服务端在 SQLite WAL `BEGIN IMMEDIATE` 排他写事务中对 `active_bindings(vid PRIMARY KEY)` 原子写入双方记录；任何并发竞争最多仅 1 组成功，其余确定性返回 `409 Conflict`。 |
| **越权第三方访问 / 解绑后滞留访问** | 未绑定第三方或已解绑旧方尝试发消息、拉消息、下载附件。 | 所有 API 强制 Ed25519 请求签名鉴权（含时间戳防重放）；服务端严格校验当前有效 `relationship_id` 成员归属；解绑立即撤销关系并清除待投递队列。 |
| **设备丢失或被盗** | 遗失已授权设备，攻击者企图继续收发消息。 | 设备本地数据使用 Scrypt + AES-256-GCM 静态加密；支持通过账户主身份立即撤销丢失设备，服务端实时阻断已撤销设备的一切请求，并向对端推送设备变更安全提醒。 |
| **本地数据库与备份泄露** | 窃取本地 SQLite 文件或备份包。 | 敏感表载荷全部以 AES-256-GCM 静态加密存储；导出备份采用 Scrypt (`n=2^15`) + AES-256-GCM 认证封装，错误口令或篡改备份均拒绝恢复。 |

---

## 4. 诚实安全边界与已知限制（必须公开披露）

1. **服务器仍可观察的通信元数据（Server-Observable Metadata）**：
   - 注册的 `V-ID`、设备列表及设备注册/撤销时间；
   - 当前有效绑定的双方 `V-ID`、`relationship_id`、绑定与解除绑定时间；
   - 消息中继时间戳、发送者/接收者 `V-ID` 与 `device_id`、密文字节长度、加密附件 blob 大小、客户端轮询/在线连接时机与网络源 IP。
   - *说明*：中继服务器看不到消息明文、书信/回忆类别、附件原始文件名与内容，但仍可观察上述通信流量元数据。后续版本可研究 Sealed Sender、填充（Padding）与流量混淆以进一步降低元数据暴露。
2. **唯一绑定边界**：
   - 唯一绑定严格以 `V-ID` 为单位在服务端原子强制执行。系统**不能也不宣称**能从物理世界绝对阻止同一个人注册多个不同 `V-ID`。
3. **密码学与审计状态**：
   - `hardware_hsm = false`（0.1.0 Alpha 在 macOS Host Bridge 上使用软件密钥存储 + 可选系统 Keychain 适配，非独立硬件 HSM）；
   - `independent_audit = "not_performed"`；
   - `production_clearance = false`；
   - 未经独立第三方密码学安全审计前，**不得宣称系统绝对安全或无法破解**。
4. **Time Capsule（时间胶囊）安全边界**：
   - 0.1.0 Alpha 的时间胶囊采用 **`client_scheduled_hide`（客户端定时隐藏）**：内容经过端到端加密传输并在客户端本地加密保存，UI 在到达 `unlock_at` 前隐藏正文；
   - **明确声明**：这**不是**密码学时间锁加密（如 VDF / drand timelock encryption）。若用户修改本地系统时钟或直接修改开源客户端代码，已送达本地的胶囊可提前解密。真正具备密码学时间限制的方案列为后续研究项，绝不夸大。
5. **运行环境边界**：
   - 0.1.0 Alpha 运行在 macOS Host Bridge（本地 Python + 现代浏览器 UI / HTTP API），尚非 Veltrix Native ARM64 裸机原生二进制，绝不冒充已完成的 VOS 裸机版本。
