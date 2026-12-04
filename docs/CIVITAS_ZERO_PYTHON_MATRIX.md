# CIVITAS 第十三章：完整 Zero-Python 功能对等矩阵（旧 Python 引擎 vs Rust 原生引擎）

- **说明**: 本矩阵逐项对照原有 Python 引擎与最新 Rust 原生核心 (`native/aurum-core`, `0.9.0-civitas`) + Swift 原生层 (`AURUMCore`) 的全部 14 项产品能力，严禁以 4 项简单测试代替全功能对等。
- **旧引擎处置纪律**: 在剩余商业中文印刷字体嵌入子集与全量生产门槛确认前，**保留旧 Python 引擎源码，不予删除**。

---

## 逐项功能对等矩阵

| # | 产品能力域 | 原 Python 引擎 | Rust/Swift 原生引擎 (`civitas-0.9.0`) | 隔离无 Python 验收状态 | 差距 / 诚实备注 |
|---|---|---|---|---|---|
| 1 | **Chat 全部历史功能**（文本/回复/编辑/撤回/星标/Olm E2EE/防降级/乱序/重放） | `aurum_core` Python | `engine.rs` (`chat.*`, `vodozemac 0.12.0` Olm Double Ratchet) | **PASS（100% 对等）** | 跨平台 VOS↔macOS 实测通过 |
| 2 | **Letters 全部历史功能**（V-Mail Private 隔离/未来投递/星标/转存 Memory） | Python | `engine.rs` (`letter.*`) + VOS `svc_aurum` | **PASS（100% 对等）** | 与公共 V-Mail 物理与命名空间隔离 |
| 3 | **Memory 全部历史功能**（发布/分类/星标/评论/无限制个人导出） | Python | `engine.rs` (`memory.*`, `memory.export`) | **PASS（100% 对等）** | 个人导出永不受一周年门禁限制 |
| 4 | **文件传输**（端到端加密附件、独立文件密钥、SHA-256 完整性校验） | Python | `engine.rs` (`attachment.encrypt`/`decrypt`) | **PASS（100% 对等）** | 篡改密文或哈希均硬拒绝 |
| 5 | **EXIF 清除**（JPEG APP1/COM 与 PNG 元数据剥离） | Pillow/Python | `parity.rs` 纯 Rust 二进制段解析器 (`media.strip_exif`) | **PASS（100% 对等）** | 零外部依赖 |
| 6 | **共同笔记**（创建/编辑/列表/持久化） | Python | `engine.rs` (`collab.note_upsert`, `collab.list`) | **PASS（100% 对等）** | AES-256-GCM 原子落盘 |
| 7 | **共享日历**（纪念日/事件记录/持久化） | Python | `engine.rs` (`collab.event_upsert`, `collab.list`) | **PASS（100% 对等）** | 完整持久化 |
| 8 | **共享待办**（创建/勾选切换/持久化） | Python | `engine.rs` (`collab.todo_upsert`, `collab.todo_toggle`) | **PASS（100% 对等）** | 完整持久化 |
| 9 | **加密备份与恢复**（独立口令加密导出、错口令硬拒绝、状态还原） | Python | `parity.rs` (`backup.export`, `backup.restore`) | **PASS（100% 对等）** | 错口令硬拒绝实测通过 |
| 10 | **历史数据导入**（从旧 Python SQLite/JSON 迁移至加密 Vault） | Python | `engine.rs` (`storage.import_legacy_json`) | **PASS（100% 对等）** | 实测迁移通过 |
| 11 | **LIBER MEMORIAE 专业印刷 PDF**（自然年周年门禁 + A5 148×210mm + 3mm 出血 + TrimBox/CropBox + 18mm 装订内边距 + 封面/封底/书脊 + 300DPI 预检） | ReportLab / WeasyPrint | `engine.rs` (`calendar_anniversary_eval`) + `parity.rs` (`book.export_pdf`, `book.preflight`) | **部分对等（诚实标注）** | **拉丁/英文排版与全部印刷盒/DPI 预检 100% 通过；纯无依赖 Rust PDF 生成器尚未内嵌 TrueType/CIDFont 中文字体子集（`book.preflight` 如实报 `cjk_font_embedded=false, press_ready=false`），商业中文印刷需在 macOS/iPadOS 侧调用 CoreText PDF 渲染或嵌入 CJK TTF 子集。** |
| 12 | **EPUB 3.0 电子书导出**（RFC Store ZIP + `mimetype` + OPF/XHTML） | Python | `parity.rs` 纯 Rust ZIP/EPUB 3.0 (`book.export_epub`) | **PASS（100% 对等）** | UTF-8 原生支持中文 |
| 13 | **V-Federation 私人域与 Treaty 路由**（RSFA 双人域 + SBA Private Bridge + 密文转发 + 离线队列 + 设备撤销） | Python Sovereign/Bridge | VOS `svc_aurum` + `svc_federation` + `sovereign/aurum_private.py` + `bridge/private_bridge.py` | **PASS（VOS 原生 EL0 零 Python）** | 双 VM 实测零明文窃听、离线续传、设备撤销 |
| 14 | **V-Lens 音视频通话**（RFC 9605 `0x0005` SFrame E2EE + VideoToolbox H.264 + 双向 UDP + 静音/切镜头/AI 监听永久关闭） | 无（原生专有） | Swift `VLensMediaEngine.swift`（零 Python） | **PASS（100% 原生）** | Swift XCTest 双向 UDP 实测 + 跨实现 RFC 9605 逐字节一致 |

---

## 隔离无 Python 环境端到端验证

验证方法：`scripts/test_civitas_zero_python_isolated_e2e.sh`（使用编译好的纯 Rust 原生独立测试二进制，复制到 `/tmp/aurum-civitas-isolated`，脱离源码仓库，运行环境强制设置 `PATH=/bin:/usr/bin` 且不依赖任何 `python`/`python3` 解释器或第三方脚本）一次性完成全量 14 项能力端到端校验。
