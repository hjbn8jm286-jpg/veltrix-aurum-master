# AURUM IV — 通信与唯一绑定协议规范（v1）

> **Among billions, one connection.**  
> **亿万人海，唯一连接。**

---

## 1. 身份与设备模型（V-ID & Authorized Devices）

- **用户主身份 (`V-ID`)**：每个用户拥有独立 `Ed25519` 主身份密钥对 `IK_account`；`vid = "vid:aurum:" + sha256(IK_account_pub)[:16]`。
- **授权设备 (`Device`)**：每台设备拥有：
  - `device_id`（唯一设备标识）
  - `device_sig_key`（独立 `Ed25519` 签名密钥对）
  - `device_dh_key`（独立 `X25519` 身份协议密钥对 `IK_dh`）
  - `signed_prekey`（`X25519` `SPK`，由 `device_sig_key` 对 `("AURUM-IV-SPK-v1" || spk_id || spk_pub)` 签名）
  - `one_time_prekeys`（一次性 `X25519` 预密钥池 `OPK[]`，每个仅被服务端分发一次即原子标记已消费）
  - **设备授权证书**：由用户主身份 `IK_account` 对 `("AURUM-IV-DEV-AUTH-v1" || vid || device_id || device_sig_pub || device_dh_pub || issued_at)` 签名，证明该设备归属于该 `V-ID`。
- **HTTP 请求鉴权**：所有写操作与敏感读操作均须携带 `Ed25519` 请求签名头：
  - `X-Aurum-VID`
  - `X-Aurum-Device-ID`
  - `X-Aurum-Timestamp`（允许偏差 `±120s`）
  - `X-Aurum-Nonce`（单次防重放随机值）
  - `X-Aurum-Signature`（对 `METHOD || PATH || TIMESTAMP || NONCE || SHA256(BODY)` 的签名）

---

## 2. 严格双向唯一绑定协议（Atomic 1:1 Binding）

### 2.1 数据库原子不变量
```sql
CREATE TABLE active_bindings (
    vid             TEXT PRIMARY KEY,
    peer_vid        TEXT NOT NULL UNIQUE,
    relationship_id TEXT NOT NULL,
    bound_at        TEXT NOT NULL,
    CHECK (vid != peer_vid)
);
```
- 任意绑定确认必须在 `BEGIN IMMEDIATE` 事务中同时校验双方均不在 `active_bindings`，并原子插入 `(vid_a, vid_b, rel_id)` 与 `(vid_b, vid_a, rel_id)`。
- 任何并发请求在事务提交时因 `PRIMARY KEY (vid)` / `UNIQUE (peer_vid)` 约束必然被数据库原子拒绝（`409 Conflict`）。

### 2.2 双向主动确认状态机
1. **发起邀请 (`POST /v1/bindings/invite`)**：
   - 发起方 A 必须当前未绑定。
   - 服务端生成一次性 `invite_code`（例如 `AURUM-XXXX-XXXX`）、`invite_token`（32 字节高熵随机值）、深度链接 `aurum4://bind?code=...&token=...`、过期时间（默认 24 小时），状态 `open`。
2. **受邀方接受 (`POST /v1/bindings/accept`)**：
   - 受邀方 B 必须当前未绑定且 `B != A`。
   - 校验邀请有效、未过期、未被他人占用；记录 B 的主动确认签名，将邀请状态原子置为 `pending_creator_confirm`。
3. **发起方最终确认 (`POST /v1/bindings/confirm`)**：
   - 发起方 A 在界面上核验受邀方 B 的 `V-ID` 与身份指纹后主动点击确认。
   - 服务端在 `BEGIN IMMEDIATE` 事务内再次检查 A 与 B 均未绑定，生成全新 `relationship_id = "rel_" + uuid4`，原子写入 `relationships(status='active')` 与 `active_bindings` 双行，并将该用户其他未完成邀请全部自动置为 `cancelled`。
4. **独立解除绑定 (`POST /v1/bindings/unbind`)**：
   - 任意一方（A 或 B）均可单方面发起，无须对方批准。
   - 原子删除 `active_bindings` 中双方记录，更新 `relationships.status = 'unbound'`、`unbound_at`、`unbound_by`，立即清空该 `relationship_id` 尚未投递的中继队列并拒绝后续一切通信与附件访问。
5. **重新绑定数据隔离**：
   - 解除后再绑定必然分配全新 `relationship_id`，客户端按 `relationship_id` 严格分桶存储消息、书信、回忆、星图、时间胶囊与棘轮状态，绝不自动迁移旧关系数据。

---

## 3. 端到端加密协议（Signal X3DH + Double Ratchet）

### 3.1 密钥交换（X3DH）
发起方 Alice 向响应方 Bob 建立会话时，从服务端拉取 Bob 目标设备的 PreKey Bundle：
1. 校验设备授权证书签名（由 Bob 的 `IK_account` 签发）。
2. 校验 `IK_dh` 绑定签名与 `SPK` 签名（由 Bob 的 `device_sig_key` 签发）。
3. 生成临时 X25519 密钥对 `EK_A`。
4. 计算：
   - `DH1 = X25519(IK_dh_A, SPK_B)`
   - `DH2 = X25519(EK_A, IK_dh_B)`
   - `DH3 = X25519(EK_A, SPK_B)`
   - `DH4 = X25519(EK_A, OPK_B)`（若获取了 OPK）
5. `SK = HKDF-SHA256(ikm = 0xFF*32 || DH1 || DH2 || DH3 [|| DH4], salt = 0x00*32, info = "AURUM-IV-X3DH-v1", len = 32)`。
6. 首条消息携带 `x3dh_init` 头（含 `sender_ik_dh`, `ek_pub`, `used_spk_id`, `used_opk_id`），响应方 Bob 复现同一 `SK` 初始化 Double Ratchet 并立即销毁本地已使用的 `OPK` 私钥。

### 3.2 Double Ratchet（前向保密 + 密钥轮换 + 防重放）
- **Root KDF (`KDF_RK`)**：`HKDF-SHA256(ikm=dh_out, salt=root_key, info="AURUM-IV-DR-ROOT-v1", len=64)` → `(new_root_key[32], new_chain_key[32])`。
- **Chain KDF (`KDF_CK`)**：
  - `message_key = HMAC-SHA256(chain_key, b"\x01")`
  - `next_chain_key = HMAC-SHA256(chain_key, b"\x02")`
- **Nonce 派生**：`nonce = HKDF-SHA256(ikm=message_key, salt=b"", info="AURUM-IV-NONCE-v1" || msg_id, len=12)`。
- **AEAD 加密**：`AES-256-GCM(key=message_key, nonce=nonce, plaintext=payload_json_bytes, aad=canonical_aad)`。
- **AAD 绑定字段**：`protocol_version`, `relationship_id`, `sender_vid`, `sender_device_id`, `recipient_vid`, `recipient_device_id`, `dh_pub`, `pn`, `n`, `msg_id`。
- **乱序与防重放**：
  - 跳过消息密钥缓存上限 `MAX_SKIP = 256`；用完即删；
  - 记录每个会话的 `seen_msg_ids` 与已消费 `(dh_pub, n)`，任何重复投递均直接抛出 `ReplayDetectedError`。

### 3.3 Safety Number（安全号码与二维码验证）
对双方 `(vid, ik_account_pub, device_dh_pub)` 按字典序排序后，各自执行 5200 轮迭代 `SHA-512` 哈希，截断拼接为 12 组 × 5 位数字（共 60 位），并编码为标准 QR 码矩阵 SVG，用于线下/语音核验以防范中间人攻击。

### 3.4 加密附件协议
1. 客户端生成随机 32 字节 `file_key` 与 12 字节 `file_nonce`。
2. 使用 `AES-256-GCM` 加密原始文件字节（`aad = relationship_id || attachment_id`），得到 `ciphertext_blob`。
3. 仅上传 `ciphertext_blob` 至中继/V-Drive 存储，服务端只记录 `attachment_id`, `relationship_id`, `ciphertext_sha256`, `size_bytes`。
4. 将 `{attachment_id, file_key_b64, file_nonce_b64, plaintext_sha256, filename, mime_type, size_bytes}` 放入 Double Ratchet 加密消息体发给对方。
5. 接收方解密消息获取 `file_key`，下载 `ciphertext_blob`，校验 `ciphertext_sha256`、`AES-256-GCM` 标签与 `plaintext_sha256`。

---

## 4. 加密应用层载荷类型（服务器完全不可见）

所有业务事件均封装在 Double Ratchet 解密后的明文 JSON 中：
- `text`：文字消息（支持 `reply_to`）
- `attachment`：图片 / 语音 / 文件消息（携带加密附件密钥与元数据）
- `receipt`：送达回执 / 可选已读回执
- `letter`：专属书信（电子信纸样式、手写笔迹附件、预约显现时间 `deliver_at`）
- `memory`：共同私人纪念馆条目（照片/文字/录音/纪念日/故事，支持 `constellation_star: bool`）
- `constellation_toggle`：双方共同选择在双星星座中点亮或收起某条回忆
- `time_capsule`：加密时间胶囊（`unlock_at` + `lock_mode: "client_scheduled_hide"` 诚实标识）
- `device_notice`：授权设备新增/撤销安全通告
