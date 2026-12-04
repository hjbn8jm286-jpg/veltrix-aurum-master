# AURUM IV — NATIVITAS 0.6.0 原生架构专项验收报告

- **版本 / 分支**：`0.6.0-nativitas` / `native-reconstruction-0.6.0`
- **工程代号**：`AURUM IV — NATIVITAS`
- **验收时间**：2026-12-04
- **验收结论**：
  - **macOS 客户端**：**通过真原生架构验收**（0 行 `WebKit`/`WKWebView`、0 个 `.html/.css/.js` 打包资源、0 个 `localhost` TCP 监听端口、真实 SwiftUI/AppKit/PDFKit/AVFoundation 视图树与 41 个原生 Accessibility 节点、独立移动至 `/tmp` 目录运行与退出 0 残留、真实调用 `aurum-crypto-core` Rust `vodozemac 0.12` 与全部业务引擎）。
  - **生产放行门槛**：**`production_clearance = false`**（严格维持不变：独立第三方密码学审计、Aikido 认证扫描、物理双机长稳验收、App Store 代码签名与公证尚未完成）。

---

## 一、重构前真实架构审计（见 `docs/NATIVITAS-PRE-AUDIT.md` 摘要）

| 审计必答题 | 0.5.0-master 真实答案 |
|---|---|
| 1. 四个主要栏目是否采用原生控件？ | **否**。Chat / Letters / Memory / Me 全部由 `aurum_iv/ui/static/` HTML/CSS/JS 在 `WKWebView` 中渲染。 |
| 2. SwiftUI 是否仅仅作为网页容器？ | **是**。原 `ContentView.swift` 仅包裹 `NSViewRepresentable(WKWebView)` 加载 `http://127.0.0.1:8791/`。 |
| 3. 应用是否依赖本地 HTTP 服务才能显示界面？ | **是**。原 `RuntimeBridge.swift` 启动 `BaseHTTPServer` 监听 `127.0.0.1:8791`，否则界面白屏。 |
| 4. 应用包是否依赖开发仓库网页资源？ | 构建时曾将 `aurum_iv/ui/static/*` 复制进 `.app/Contents/Resources`，运行仍依赖网页资源渲染。 |
| 5. 此前究竟完成了哪些真实工作？ | 真实的 `vodozemac 0.12` Rust 密码学核心、防降级协议、V-Mail Private、V-Federation、Memory/Liber Memoriae 引擎、macOS Keychain 与数据目录封装；**但界面层确属网页套壳**。 |

---

## 二、重构后六层解耦架构（见 `docs/NATIVITAS-ARCHITECTURE.md`）

1. **第一层（SwiftUI / AppKit / PDFKit / AVFoundation）**：`native/macos/AURUMIV/Sources/AURUMIV/`
   - `AURUMIVApp.swift`、`RootView.swift`、`ChatView.swift`、`LettersView.swift`、`MemoryView.swift`、`MeView.swift`、`CallWindowView.swift`、`Theme.swift`
2. **第二层（Swift ViewModel 与系统能力）**：`native/macos/AURUMIV/Sources/AURUMCore/`
   - `AurumAppStore.swift`、`KeychainManager.swift`、`Models.swift`
3. **第三层（零端口安全 IPC 协议）**：`CoreIPCClient.swift`
   - 匿名 OS 管道 `stdin/stdout` 行分隔 JSON-RPC 2.0；首帧 `hello` 传 Keychain 派生态令，绝不经 `argv` 或环境变量。
4. **第四层（业务核心与 Rust 密码学）**：`native/core_ipc_service.py` + `aurum-crypto-core` (`vodozemac 0.12`)
   - 复用全部既有引擎，零重写破坏。
5. **第五层（VOS 跨平台适配层）**：`manifests/aurum-iv.manifest.json`（保持 `runtime = "host-bridge"`, `status = "linked"`，不冒充 VOS EL0 原生运行）。
6. **第六层（存储与传输）**：`~/Library/Application Support/AURUM-IV/`（自动无损迁移旧 `AURUM-IV-Aeternum`），本地单机默认 `InProcessRelayTransport`（真 Ed25519 鉴权 + 零监听端口）。

---

## 三、WebView / WebKit / 网页资源零依赖审计

### 3.1 二进制链接库审计（`otool -L "dist/AURUM IV.app/Contents/MacOS/AURUM IV"`）
- 安装包实测体积：**`5.8 MB`**（含 Release 编译的原生 Swift 二进制 + Rust `aurum-crypto-core` + 业务核心资源，无任何 Web 静态资产）。
- 实际链接的系统框架：`SwiftUI`、`AppKit`、`Foundation`、`PDFKit`、`AVFoundation`、`_AVKit_SwiftUI`、`LocalAuthentication`、`Security`、`UserNotifications`、`Combine`、`UniformTypeIdentifiers` 等纯原生 macOS 框架。
- **`WebKit.framework` 链接计数**：**`0`**（构建脚本 `scripts/build_macos_app.sh` 内置门禁，若检测到任何 `WebKit` 链接将直接构建失败）。

### 3.2 源码与安装包静态扫描
- `native/macos/AURUMIV/Sources/` 与 `native/ios/AURUMIV/Sources/` 中：
  - `WKWebView` / `import WebKit` / `127.0.0.1:8791` / `localhost:8791` 出现次数：**`0`**（由自动化测试 `tests/test_nativitas_ipc.py` 强制门禁）。
- `dist/AURUM IV.app` 内 `.html` / `.css` / `.js` 文件数量：**`0`**（原独立 Web 客户端完整保留在开发仓库 `aurum_iv/ui/`，打包时已明确排除）。

---

## 四、独立安装包移动运行、零端口与进程清单证据

将 `dist/AURUM IV.app` 复制到完全脱离开发仓库的临时隔离路径 `/tmp/aurum-nativitas-standalone/AURUM IV.app` 并直接 `open` 启动：

1. **进程清单（运行中）**：
   - 主进程：`PID 56315` — `/private/tmp/aurum-nativitas-standalone/AURUM IV.app/Contents/MacOS/AURUM IV`（RSS `112,784 KB` ≈ `110 MB`）
   - 唯一子进程：`PID 56622` (`PPID 56315`) — `Python -u .../AURUM IV.app/Contents/Resources/AURUM-IV/native/core_ipc_service.py`（RSS `5,536 KB` ≈ `5.4 MB`，100% 指向 `.app` 内部资源路径，**不依赖开发仓库绝对路径**）
   - **WebKit 子进程数（`WebContent` / `Networking` / `GPU`）**：**`0`**
2. **localhost HTTP 监听端口审计**：
   - 对父子进程执行 `lsof -nP -a -p 56315,56622 -iTCP -sTCP:LISTEN`
   - 实测结果：**`NO_TCP_LISTEN_PORTS`**（完全零本地 HTTP/TCP 端口依赖）。
3. **优雅退出进程清理验收**：
   - 执行 `osascript -e 'tell application id "com.veltrix.aurum-iv.nativitas" to quit'`
   - 2 秒后 `pgrep -fl "AURUM IV|core_ipc_service"` 实测结果：**`ZERO_RESIDUAL_PROCESSES`**（主进程与核心子进程 0 残留）。

---

## 五、macOS Accessibility 运行时原生视图层级证据

通过 macOS Accessibility (`AXUIElement` / `computer_app_state`) 实时读取运行中独立包（`PID 56315`）的窗口元素树：

- 共探测到 **41 个真实 macOS 原生控件节点**：
  - `AXWindow` (`AURUM IV`, `1800x1344` Retina)
  - `AXSplitGroup` (`NavigationSplitView` 原生分栏)
  - `AXScrollArea` → `AXOutline` (`description="Sidebar"`) → 4 个真实 `AXRow` (`Chat / 聊天`、`Letters / 书信`、`Memory / 回忆`、`Me / 我的`)
  - `AXToolbar`（原生窗口标题栏、侧栏折叠按钮、顶部搜索框 `AXTextField`、操作按钮 `AXButton`）
  - 内容区：`AXGroup` / `AXScrollArea` / `AXTextField` / `AXRadioGroup` (`NSSegmentedControl`) / `AXCheckBox` (原生 `Toggle`)
- **`AXWebArea` 数量**：**`0`**（彻底排除任何 WebView 嵌入）。

---

## 六、四大栏目原生窗口实机运行截图

以下 4 张截图均采集自移动至 `/tmp/aurum-nativitas-standalone/AURUM IV.app` 后的独立运行实例：

1. **Chat · 聊天**：`artifacts/screenshots/nativitas-01-chat.webp`
2. **Letters · 书信 (V-Mail Private)**：`artifacts/screenshots/nativitas-02-letters.webp`
3. **Memory · 回忆 & LIBER MEMORIAE 纪念书**：`artifacts/screenshots/nativitas-03-memory.webp`
4. **Me · 我的 (macOS Grouped Form 设置)**：`artifacts/screenshots/nativitas-04-me.webp`

---

## 七、自动化测试与全量回归证据

| 测试套件 | 命令 | 结果 | 覆盖重点 |
|---|---|---|---|
| **Swift 原生测试 (`XCTest`)** | `swift test` (`native/macos/AURUMIV`) | **4/4 PASS** | `AURUMCore` IPC 真实拉起、无 WebKit 静态断言、Keychain/Model 编码、真实 `core.state` + `domain` + `letters` + `memory` 业务调用 |
| **NATIVITAS IPC 与防回退门禁** | `tests/test_nativitas_ipc.py` | **2/2 PASS** | stdio JSON-RPC 全周期（`hello`→配对→发消息→发书信→发回忆→纪念书预览→退出）+ macOS/iOS 源码 0 WebKit/localhost 断言 |
| **全量历史回归套件** | `python3 -u -m unittest discover -s tests` | **89/89 PASS** | `vodozemac 0.12` Olm 协议与防降级、TLS 固定证书、V-Mail Private、V-Federation、Memory/Liber Memoriae、Confluence C1、协作与支付模拟 |

---

## 八、重构前后性能与架构对照表

| 指标 | 重构前 (`0.5.0-master` 网页套壳) | 重构后 (`0.6.0-nativitas` 真原生) | 改善结论 |
|---|---|---|---|
| UI 渲染引擎 | `WKWebView` (HTML/CSS/JS DOM) | SwiftUI + AppKit + PDFKit + AVFoundation | 100% 真原生控件 |
| 链接 `WebKit.framework` | 是 | **否 (0)** | 彻底移除浏览器引擎 |
| 本地 TCP / HTTP 监听端口 | 1 个 (`127.0.0.1:8791`) | **0 个 (`NO_TCP_LISTEN_PORTS`)** | 消除本地 Web 攻击面与端口冲突 |
| WebKit 伴生进程 | 3 个 (`WebContent`/`Networking`/`GPU`) | **0 个** | 显著降低进程开销与启动抖动 |
| 运行内存 (实测 RSS) | 主进程 + WebKit 多进程 (典型 >260–400 MB) | 主进程 `110 MB` + IPC 核心 `5.4 MB` ≈ **`115.4 MB`** | 内存占用下降一半以上 |
| Accessibility 原生控件树 | 仅 `AXWebArea` | 41+ 原生 `AXSplitGroup`/`AXOutline`/`AXToolbar` 节点 (`0 AXWebArea`) | 完整支持 macOS 无障碍与快捷键 |
| `.app` 内含网页文件 | 存在 `aurum_iv/ui/static/*` | **0 个 `.html/.css/.js`** | 独立安装包完全自包含且纯净 |

---

## 九、已知缺陷、诚实局限与外部阻塞项（严禁虚报）

1. **未完成代码签名与 Apple 公证 (Notarization)**：当前 `dist/AURUM IV.app` 为本地 ad-hoc 构建，尚未申请 Apple Developer ID 签名及公证。
2. **业务核心过渡分层**：第四层业务引擎目前由打包在 `.app/Contents/Resources/AURUM-IV/` 内的 `core_ipc_service.py` + 编译态 Rust `aurum-crypto-core` 提供，并通过匿名 `stdin/stdout` 管道通信（零端口、用户无感、无外部路径依赖）；中长期目标为通过 **UniFFI / Rust FFI 直接静态链接**，彻底移除嵌入式 Python 运行时。
3. **实时音视频媒体流**：`CallWindowView.swift` 已实现真正的 `AVFoundation` 原生本地摄像头采集与预览、系统麦克风/屏幕共享入口及单对单通话窗口，但尚未集成原生 `WebRTC.xcframework` / `ScreenCaptureKit` 远端推拉流与端到端 SFrame 帧加密（仍按诚实基线标注为 DTLS-SRTP / 待联调）。
4. **iOS / iPadOS 真机与核心 FFI**：`native/ios/AURUMIV/` 已确认 0% WebView 且已补充 `CallKit` / `AVFoundation` / `LocalAuthentication` 原生能力，但其 `AurumIOSStore` 仍为内存存储，待 Rust `XCFramework` 编译接入后方可声明 iOS 真核心打通。
5. **外部发布门槛阻塞**：
   - 独立第三方密码学安全审计：`not_performed`
   - Aikido 静态安全扫描：本轮尝试调用 `aikido_scan_paths` 返回网络连接超时（`not_completed`，未假冒通过）
   - 物理双机跨网长稳联调：尚未执行真机实测
   - 因此 `production_clearance` 严格维持 **`false`**。
