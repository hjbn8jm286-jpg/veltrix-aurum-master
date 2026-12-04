# AURUM IV — VOS 深度集成、跨平台规划与研发路线

> **Among billions, one connection.**  
> **亿万人海，唯一连接。**

---

## 1. VOS / Veltrix SDK 深度集成规范

`aurum_iv/sdk_bridge.py` 提供统一抽象层，使业务逻辑不直接耦合宿主 OS，严格按以下边界接入 7 项系统服务：

| 系统服务 | 接入方式（0.1.0 Alpha Host Bridge） | 数据隔离与安全约束 |
|---|---|---|
| **V-ID** | `VIDBridge` 生成与管理 `Ed25519` 主身份 (`vid:aurum:...`)，并与 `veltrix-federation/identity` 的 Ed25519 指纹和签名格式兼容；可只读检测本机 Federation/Romantica 身份状态。 | 私钥永不出本机加密库；不向 V-Memory 广播身份关系。 |
| **V-Vault** | `VVaultBridge` 使用 Scrypt (`n=2^15`) + AES-256-GCM 保护本地主密钥、设备私钥与加密数据库，并支持可选 macOS Keychain 适配。 | 明确标记 `hardware_hsm=false`；中继服务器永不持密钥。 |
| **V-Drive** | `VDriveBridge` 在独立隔离沙箱目录（`0700`）按 `relationship_id` 分桶存放 AES-256-GCM 密文附件，支持写零覆盖 + unlink 清理。 | 绝不向共享 V-Drive 写入明文私人媒体。 |
| **V-Federation** | `VFederationBridge` 采用 Ed25519 请求鉴权与零知识密文信封格式，兼容 `veltrix_pulse` / `veltrix_vault` 跨节点零知识转发约定。 | 服务器仅作为盲中继，不持解密密钥。 |
| **V-Permission** | `VPermissionBridge` 实行能力白名单（`vault.use`, `drive.read/write`, `event.publish`, `aurum.bind`, `aurum.crypto`, `aurum.network`），显式拒绝 `memory.write` 与 `agent.invoke`。 | 阻止 AI Agent 或其他应用默认读取私人消息。 |
| **V-Theme** | `VThemeBridge` 同步 `Cosmos`, `Aurora`, `Eternity`, `Serenity` 主题与 AURUM IV 古典金/曜石黑/象牙白设计令牌。 | 支持无障碍与低动态模式。 |
| **V-Package** | `manifests/aurum-iv.manifest.json` 遵循 `veltrix-manifest-v1` 规范，显式声明 `runtime: "host-bridge"` 与隔离策略。 | 不覆盖现有 `Veltrix-Romantica` 未提交工作树，提供即插即用注册清单。 |

### 硬隔离红线（自动化测试强制校验）
- 私人聊天、书信、回忆、时间胶囊与密钥**绝不自动写入** `V-Memory`、`~/Veltrix-Workspace/memory/SHARED.md`、Notion 或任何外部共享记忆系统。
- **绝不调用**第三方 AI API 自动上传或分析私人聊天内容。

---

## 2. 跨平台规划

| 阶段 | 目标平台 | 共享核心与架构 |
|---|---|---|
| **第一阶段（当前 0.1.0 Alpha）** | **macOS 与 VOS Bridge**（兼兼容 Linux/Windows POSIX 运行） | 统一协议规范（X3DH + Double Ratchet + Atomic 1:1 Binding）、零知识中继服务端、本地加密客户端核心与桌面 Web/Bridge 界面。 |
| **第二阶段** | **iOS、Android、Windows、Linux** | 将 `aurum_iv/crypto` 协议逻辑以同一测试向量导出为共享 Rust/C-ABI 核心库（与 0.1.0 协议字节级兼容），接入 iOS Secure Enclave / Android Keystore / Windows DPAPI / Linux Secret Service，分别构建 SwiftUI / Kotlin / 桌面原生壳。 |
| **第三阶段（R5）** | **Veltrix Native (VOS) 原生应用** | 依托 Veltrix Native 内核（`svc_net` 补齐 TLS + `V-FS` 加密卷 + 原生窗口合成器），将核心编译为 `aarch64-unknown-none` EL0 原生 ELF 应用，通过 `V-IPC` / `V-SHM` 对接内核服务。 |

---

## 3. 连续开发路线（R0 – R5）

- **R0（已完成）**：既有系统审计、密码协议与许可证评估、威胁模型、元数据披露、独立仓库与品牌设计规范。
- **R1（0.1.0 Alpha 实现）**：V-ID、独立授权设备密钥、服务端原子 1:1 唯一绑定（事务 + 唯一约束 + 双向确认 + 单方解绑）、Signal X3DH + Double Ratchet、Safety Number + QR、本地静态加密存储。
- **R2（0.1.0 Alpha 实现）**：双设备真实 HTTP 网络端到端加密文字通信、消息回复、送达状态、可选已读回执、可选在线状态、设备变更提醒与完整安全对抗验收测试。
- **R3（0.1.0 Alpha 实现）**：图片、语音、文件端到端加密附件传输、离线消息同步、本地加密历史记录与本地明文检索、加密备份与恢复。
- **R4（0.1.0 Alpha 实现）**：Letters（电子信纸/手写画板/预约显现）、Memories（私人纪念馆）、Constellation（确定性双星视觉标识与星图）、Time Capsule（诚实标注 `client_scheduled_hide`）、Quiet Space（零压迫静谧空间）及 Classical Gold / Obsidian / Ivory 精致界面。
- **R5（后续阶段）**：多端 Rust 共享密码核心、移动端硬件安全密钥（Secure Enclave / Keystore）、端到端加密音视频通话（WebRTC SRTP + DTLS/MLS）、独立第三方密码审计、以及 Veltrix Native 裸机原生迁移。
