# AURUM IV — NATIVITAS 0.6.0 原生架构重构设计书与功能迁移矩阵

- **工程代号**：`AURUM IV — NATIVITAS`
- **分支 / 版本**：`native-reconstruction-0.6.0` / `0.6.0-nativitas`
- **安全状态**：`production_clearance = false`（保持内部实验状态，等待独立密码学审计、Aikido 认证扫描与物理双机验收）

---

## 1. 重构前后架构对比

### 1.1 重构前 (`0.5.0-master` — 已定性为网页套壳)

```
┌──────────────────────────────────────────────────────────────────────┐
│  AURUM IV.app (SwiftUI 外壳 · 伪原生)                                  │
│  └── ContentView.swift -> NSViewRepresentable(WKWebView)             │
│        │  HTTP GET http://127.0.0.1:8791/ (index.html + CSS + JS)    │
│        ▼                                                             │
│  RuntimeBridge.swift ──spawn──▶ python3 aurum_iv/ui/app.py           │
│                                 (BaseHTTPServer 监听 127.0.0.1:8791) │
│                                 ├── 返回 aurum_iv/ui/static/*        │
│                                 └── 调用 AurumClient / Rust Sidecar  │
└──────────────────────────────────────────────────────────────────────┘
  问题：
  1. 链接 WebKit.framework；核心 4 栏目全由 WKWebView DOM 渲染；
  2. 强依赖 localhost:8791 本地 HTTP 服务器才能显示任何界面；
  3. 需要额外 WebKit WebContent/GPU/Networking 进程；
  4. 无真正 macOS 原生控件树（Accessibility 仅暴露 AXWebArea）。
```

### 1.2 重构后 (`0.6.0-nativitas` — 六层解耦真原生架构)

```
┌─────────────────────────────────────────────────────────────────────────┐
│ 第一层：SwiftUI / AppKit / PDFKit / AVFoundation 原生表现层               │
│   native/macos/AURUMIV/Sources/AURUMIV/                                 │
│   ├── AURUMIVApp.swift   (WindowGroup + 原生独立通话窗口 + 菜单栏 + 快捷键)│
│   ├── RootView.swift     (NavigationSplitView 4 栏 + Touch ID 应用锁)    │
│   ├── ChatView.swift     (LazyVStack + 右键菜单 + 文件拖拽 + AVKit 预览) │
│   ├── LettersView.swift  (HSplitView + TextEditor + NSSavePanel 导出)   │
│   ├── MemoryView.swift   (Text-first 发布 + 筛选 + PDFKit.PDFView 纪念书)│
│   ├── MeView.swift       (Grouped Form 设置 + 专属域名 + 折叠高级诊断)   │
│   └── CallWindowView.swift (AVCaptureSession + AVCaptureVideoPreview)   │
├─────────────────────────────────────────────────────────────────────────┤
│ 第二层：Swift ViewModel 与应用状态管理 (`AURUMCore`)                      │
│   native/macos/AURUMIV/Sources/AURUMCore/                               │
│   ├── AurumAppStore.swift (@MainActor ObservableObject 状态树)           │
│   ├── KeychainManager.swift (Security.framework + LocalAuthentication)  │
│   └── Models.swift        (全量类型安全 Codable 模型)                    │
├─────────────────────────────────────────────────────────────────────────┤
│ 第三层：类型安全业务服务接口 (`CoreIPCClient.swift`)                       │
│   - 零 TCP 端口 / 零 localhost HTTP / 零 WebView                        │
│   - 匿名 OS Pipe (stdin/stdout) 行分隔 JSON-RPC 2.0 协议                 │
│   - 首帧 `hello` 传 Keychain 派生口令（不走 argv/env）                    │
│   - 子进程异常崩溃自动拉起恢复；App 退出 SIGTERM/clean exit 零残留         │
├─────────────────────────────────────────────────────────────────────────┤
│ 第四层：业务引擎与 Rust 密码学核心 (`native/core_ipc_service.py` + Rust)  │
│   ├── aurum-crypto-core (Rust vodozemac 0.12 Olm Double Ratchet)        │
│   ├── AurumClient (aurum-iv/2 强制防降级 + Ed25519 + AES-256-GCM)        │
│   ├── AurumDomainManager / VMailPrivateSDK / VFederationAdapter         │
│   ├── MemoryArchiveEngine / LiberMemoriaeEngine + BookPrintExporter     │
│   └── VLensPrivateRTCBridge / SharedWorkspace / PaymentReadinessEngine  │
├─────────────────────────────────────────────────────────────────────────┤
│ 第五层：VOS 系统服务及跨平台适配层（严格隔离）                             │
│   - manifests/aurum-iv.manifest.json (runtime=host-bridge, linked)      │
│   - SwiftUI 仅作 Apple 平台表现层，绝不绑定 Veltrix Native 内核            │
├─────────────────────────────────────────────────────────────────────────┤
│ 第六层：网络、加密存储与操作系统基础设施                                   │
│   - 独立应用数据目录：~/Library/Application Support/AURUM-IV/            │
│     (自动无损迁移旧 AURUM-IV-Aeternum 数据，绝不破坏密钥/消息/书信/回忆)  │
│   - 本地单机默认走 InProcessRelayTransport（零端口监听，仍跑真 Ed25519 鉴权）│
│   - 远端联机走真实 HTTPS RelayClient                                     │
└─────────────────────────────────────────────────────────────────────────┘
```

---

## 2. 既有功能逐项迁移对照矩阵 (`0.5.0-master` → `0.6.0-nativitas`)

| 领域 | 功能项 | 0.5.0 实现方式 | 0.6.0 NATIVITAS 原生实现 | 底层真实引擎 | 状态 |
|---|---|---|---|---|---|
| **框架与导航** | 4 主栏目 (Chat / Letters / Memory / Me) | WKWebView HTML Tab | `NavigationSplitView` + 原生 `List` Sidebar + `⌘1`–`⌘4` | `AurumAppStore` | 已迁移 |
| **框架与导航** | 已绑定直接进 Chat | JS 路由 | `RootView.swift` + `AurumAppStore.selectInitialTab` | `core.state` | 已迁移 |
| **框架与导航** | 古典金/曜石黑/象牙白 + 深浅模式 + 高对比 | CSS Variables | `Theme.swift` + `preferredColorScheme` + 高对比开关 | `theme.set` / `privacy.set` | 已迁移 |
| **Chat** | 文字消息 + E2EE 加密发送与接收 | HTTP `/api/send` | `ChatView.swift` 原生输入 + `LazyVStack` | `AurumClient.send_message` (`vodozemac 0.12`) | 已迁移 |
| **Chat** | 图片/视频/音频/原画/文件附件 | `<input type=file>` | `NSOpenPanel` + `.onDrop(of: [.fileURL])` + `NSImage`/`AVKit.VideoPlayer` | `send_attachment` (AES-256-GCM + SHA-256) | 已迁移 |
| **Chat** | 引用回复 / 编辑 / 撤回 / 收藏 / 表情回应 / 复制 / 局部删除 | HTML 按钮 | SwiftUI 原生 `.contextMenu` + `NSPasteboard` | `message.edit`/`recall`/`star`/`react`/`delete_local` | 已迁移 |
| **Chat** | 聊天转存至 Memory | HTTP POST | 原生右键菜单 `保存到 Memory` | `memory.from_chat` | 已迁移 |
| **Chat** | 本地加密全文搜索 | HTML Input | 原生 `.searchable` 顶栏搜索框 | `messages.search` | 已迁移 |
| **Chat** | 离线队列 & 断点续传 & 状态展示 | JS 轮询 | `AurumAppStore` 状态栏 + `messages.sync` + `resume_transfer` | `AurumClient.sync` | 已迁移 |
| **Chat** | 1:1 原生音视频通话窗口 & 屏幕共享入口 | 网页按钮 | 独立 macOS `Window("call-window")` + `AVFoundation` 摄像头预览 + 屏幕共享权限入口 | `VLensPrivateRTCBridge` (诚实标注 DTLS-SRTP 基线) | 已迁移 |
| **Chat** | 双人协作工具（笔记/日程/待办） | HTML Modal | 原生 `CollabWorkspaceSheet` (`TabView` + 原生 `List`/`DatePicker`) | `SharedWorkspace` | 已迁移 |
| **Chat** | 模拟支付（红包/礼物，Stage-1 模拟） | HTML Modal | 原生 `SimulatedPaymentSheet`（明确禁止真实资金） | `PaymentReadinessEngine` (`simulation_mode=true`) | 已迁移 |
| **Letters** | V-Mail Private 独立私人邮件域 & 专属地址 | HTML Tab | `LettersView.swift` 原生 `HSplitView` + `Powered by V-Mail Private` 标识 | `VMailPrivateSDK` + `AurumDomainManager` | 已迁移 |
| **Letters** | 写信 / 收信 / 回复 / 草稿 / 富文本风格 / 加密附件 | HTML Form | 原生 `ComposeLetterSheet` (`TextEditor` + `NSOpenPanel` + 定时投递开关) | `letters.send` / `letters.save_draft` | 已迁移 |
| **Letters** | 未来书信 & 定时投递 | HTML Form | 原生 `DatePicker` + 诚实披露「非密码学时间锁」说明 | `letters.send(deliver_at=...)` | 已迁移 |
| **Letters** | 收藏 / 搜索 / 导出 / 转存至 Memory | HTML 按钮 | `.searchable` + `NSSavePanel` 导出 + 转存按钮 | `letters.star`/`export`/`memory.from_letter` | 已迁移 |
| **Memory** | 纯文字一级发布 / 长文 / 图文 / 照片 / 视频 / 音频 / 日记 / 故事 | HTML Editor | `PublishMemorySheet` (`TextEditor` + `NSOpenPanel` + EXIF 擦除开关) | `MemoryArchiveEngine.publish` | 已迁移 |
| **Memory** | 时间轴 / 相册 / 故事与文字 / 收藏 / 搜索 | HTML Filter | 原生 `Picker(.segmented)` + `.searchable` | `MemoryArchiveEngine` | 已迁移 |
| **Memory** | 评论 / 点赞 / 收藏 / 共同编辑 / 历史版本 / 草稿恢复 | HTML 控件 | 原生列表与详情操作 + `memory.comment`/`like`/`edit`/`versions` IPC | `MemoryArchiveEngine` | 已迁移 |
| **Memory** | 个人数据随时无限制导出 | HTTP 下载 | 顶栏导出按钮 + `NSSavePanel`（不受一年锁限制） | `memory.export` | 已迁移 |
| **LIBER MEMORIAE** | 满一年解锁 + 可信时间验证（客户端不可篡改） | HTML Modal | `MemoryView` 顶部进度卡 + `LiberMemoriaeSheet` 真实倒计时展示 | `LiberMemoriaeEngine.check_unlock` | 已迁移 |
| **LIBER MEMORIAE** | 年度分卷 / 多年合集 / 封面编辑 / 章节调整 / 4 原创模板 | HTML 表单 | 原生 `Picker` / `TextField` / `Toggle` 编排器 | `LiberMemoriaeEngine.compile_book` | 已迁移 |
| **LIBER MEMORIAE** | 翻页预览 / 印刷 PDF / EPUB / 预检 / 封面封底书脊 | HTML 预览 | **`PDFKit.PDFView` (`NativePDFKitView`)** 本地渲染真 PDF 翻页预览 + `NSSavePanel` 导出套装 | `BookPrintExporter` | 已迁移 |
| **Me** | 个人资料 / 唯一 1:1 绑定与邀请码 / AURUM DOMAIN 别名 | HTML 表单 | `MeView.swift` 原生 macOS `.grouped` `Form` | `pair.create`/`accept` / `domain.set_custom` | 已迁移 |
| **Me** | 安全号码 / 已授权设备管理 / 设备撤销 | HTML 列表 | 原生只读等宽安全号码 + 设备列表撤销按钮 | `AurumClient.safety_number` / `devices.revoke` | 已迁移 |
| **Me** | 免打扰 / 已读回执 / Touch ID 应用锁 / 主题 / 备份导出 / 独立解绑 | HTML Toggle | 原生 `Toggle` + `LocalAuthentication` + `NSSavePanel` + 二次确认 `alert` | `KeychainManager` + `backup.export` + `pair.unbind` | 已迁移 |
| **Me** | 高级安全与系统诊断（默认折叠） | HTML `<details>` | SwiftUI 原生 `DisclosureGroup("高级安全与系统诊断")` | `diagnostics.snapshot` | 已迁移 |
| **Web 版本保留** | 独立 Web 客户端 (`aurum_iv/ui/`) | 混打进 `.app` | 完整保留在开发仓库供独立 Web 场景使用，**严禁打入 `AURUM IV.app`** | `aurum_iv/ui/app.py` | 已隔离 |

---

## 3. iOS 与 iPadOS 同步审计与整改结论

- **网页套壳排查**：全量扫描 `native/ios/AURUMIV/`，**0 处 `WKWebView` / `WebKit` / HTML / `localhost` HTTP**，四个核心栏目 (`ChatView`, `LettersView`, `MemoryView`, `MeView`) 与根导航 (`RootTabView`) 均为纯 SwiftUI 实现。
- **本轮同步增强**（`native/ios/AURUMIV/Sources/AURUMIV/NativeCapabilities.swift`）：
  - 接入 `LocalAuthentication`（Face ID / Touch ID 应用锁）；
  - 接入 `AVFoundation`（摄像头/麦克风系统权限状态读取与请求）；
  - 接入 `CallKit`（`PrivateCallKitManager`：`maximumCallGroups = 1`、`includesCallsInRecents = false` 严格 1:1 隐私通话配置）。
- **诚实待完成项**：iOS 端 `AurumIOSStore.swift` 目前仍使用内存状态模型，尚未链接编译为 `XCFramework` 的 Rust `vodozemac` / UniFFI 核心（需 macOS/iOS 交叉编译工具链 + 真机签名配置后完成，不在本报告中虚报已真机联调）。

---

## 4. Veltrix Native 原生架构战略隔离声明

- SwiftUI / AppKit / PDFKit / AVFoundation **仅作为 Apple 平台（macOS / iOS / iPadOS）的表现层**。
- 全部业务状态机、E2EE 协议 (`vodozemac 0.12`)、私人邮件 (`V-Mail Private`)、联邦路由 (`V-Federation`)、回忆归档 (`Memory`) 与纪念书 (`Liber Memoriae`) 均保持在平台无关的 Rust + 核心服务层。
- **绝不将 macOS 原生客户端宣称为 VOS 自研内核原生运行**；VOS EL0 / Native IPC / 原生图形合成器路线继续在 `Veltrix-Romantica-confluence` 与 VOS 内核主线独立推进。
