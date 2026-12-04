# AURUM IV — NATIVITAS 整改前真实架构审计报告（P0 紧急整改令第二章）

- **审计对象**：`AURUM IV 0.5.0-master`（commit `b8ffd37`，tag `v0.5.0-master-productization`）
- **整改分支**：`native-reconstruction-0.6.0`（工程代号：`AURUM IV — NATIVITAS`）
- **审计日期**：2026-12-04

---

## 一、五项核心审计问题明确回答（绝不遮掩）

### 1. 当前四个主要栏目是否真正采用原生控件实现？
- **macOS (`0.5.0-master`)**：**否（0% 原生业务控件，100% 网页套壳）**。Chat、Letters、Memory、Me 四个核心栏目完全由 `aurum_iv/ui/static/{index.html, css/aurum.css, js/app.js}` 在 `WKWebView` 中渲染。用户选中 Letters 按钮时看到的 DOM 路径正是 `div.app-shell > aside.nav-rail > nav.tab-list > button.tab-btn[1]`。
- **iOS / iPadOS (`0.5.0-master`)**：界面层**是** SwiftUI 原生控件（`TabView` / `NavigationStack` / `List` / `LazyVStack`，无 `WKWebView`），但业务数据层仍停留在内存占位态，尚未对接 Rust 密码学核心、CallKit、AVFoundation、PhotosUI 与加密本地库。

### 2. SwiftUI 是否仅仅作为网页容器？
- **macOS (`0.5.0-master`)**：**是**。`native/macos/AURUMIV/Sources/AURUMIV/ContentView.swift` 仅 54 行，核心代码即 `import WebKit` 与 `LocalWebView: NSViewRepresentable` 包装 `WKWebView`。对已构建的 `dist/AURUM IV.app/Contents/MacOS/AURUM IV` 运行 `otool -L` 明确可见动态链接了：
  `/System/Library/Frameworks/WebKit.framework/Versions/A/WebKit`。

### 3. 应用是否依赖本地 HTTP 服务才能显示界面？
- **macOS (`0.5.0-master`)**：**是**。`RuntimeBridge.swift` 拉起 `native/macos/run_aeternum_runtime.py --ui-port 8791`，启动 Python `HTTPServer` 在 `http://127.0.0.1:8791/` 提供 HTML/CSS/JS 与 `/api/*` 接口，`WKWebView` 必须访问该本地 HTTP 服务才能显示任何界面。

### 4. 当前应用包是否依赖开发仓库中的网页资源？
- **macOS (`0.5.0-master`)**：**是**。`scripts/build_macos_app.sh` 通过 `rsync` 将开发仓库的 `aurum_iv/ui/static/` 复制进 `AURUM IV.app/Contents/Resources/AURUM-IV/aurum_iv/ui/static/`；且 `RuntimeBridge.swift` 的 `locateRepoRoot()` 在非打包调试态会回溯源码路径，且构建脚本里 `Info.plist` 版本号仍滞留在 `0.3.0`。

### 5. 此前所谓原生客户端究竟完成了哪些真实工作？
必须如实区分已完成与未完成，不得夸大：
- **真实已完成**：
  - 独立的 arm64 Mach-O `.app` 外壳（`NSApplication`、`WindowGroup`、Dock 图标、菜单栏骨架）
  - macOS Keychain（`SecItemCopyMatching` / `SecItemAdd`）持久化保险库口令并通过 stdin 管道传递（不经过环境变量）
  - `UNUserNotificationCenter` 通知授权骨架（隐藏正文）
  - 真实的底层业务与密码学内核（`aurum_iv/*` + Apache-2.0 Rust 编译的 `aurum-crypto-core` `vodozemac 0.12` sidecar，87/87 自动化测试 PASS）
- **未完成 / 违规项**：
  - **全部核心 UI 仍为 `WKWebView` 网页套壳**，违反真正原生客户端要求
  - 无原生 `NavigationSplitView` / `List` / `TextEditor` / 右键菜单 / 文件拖拽 / `PDFKit` 纪念书预览 / `AVFoundation` 本地通话渲染 / 生物识别锁
  - 缺少 Swift `XCTest` 原生自动化测试与 macOS Accessibility 控件树验证

---

## 二、逐项技术扫描清单（整改前基线）

| 检查项 | macOS `0.5.0-master` 现状 | iOS `0.5.0-master` 现状 |
|---|---|---|
| `WKWebView` / `WebKit` | **存在**（`ContentView.swift` 直接导入并链接 `WebKit.framework`） | 无 |
| `Electron` / `Tauri` | 无 | 无 |
| HTML / CSS / JS 界面 | **核心 UI 100% 依赖** `aurum_iv/ui/static/` | 无 |
| `localhost` HTTP UI 服务 | **强依赖** `http://127.0.0.1:8791/` | 无 |
| Python Web Server (`web_app.py`) | **核心界面渲染引擎** | 未接入 |
| 原生控件 vs 网页控件占比 | **外壳 ~5% / 核心业务 UI 0% 原生，100% WebView** | **UI 100% SwiftUI 原生，业务层待对接核心** |
| `VITA 0.6.0` 既有成果检查 | 仓库与 `~/Veltrix-*` 中无 `VITA 0.6.0` 分支或目录 | 同左 |

---

## 三、NATIVITAS (`0.6.0`) 整改硬性标准

1. **macOS 原生二进制零 `WebKit` 依赖**：`grep -rn "WebKit\|WKWebView" native/macos/AURUMIV/Sources` 必须返回 0 行；`otool -L` 不得出现 `WebKit.framework`。
2. **零 `localhost` HTTP UI 服务**：彻底移除 `127.0.0.1:8791` 本地网页服务器依赖，改用 stdin/stdout 行分隔 JSON-RPC 2.0 本地安全 IPC（`native/core_ipc_service.py`）直连业务与密码学核心；原 Web 版本仅保留在 `aurum_iv/ui/` 供独立 Web 场景使用，不再打包进原生客户端 UI 渲染路径。
3. **四大栏目 100% SwiftUI + AppKit + PDFKit + AVFoundation 原生重建**：`NavigationSplitView` + `LazyVStack` + `TextEditor` + `.contextMenu` + `.onDrop` + `NSOpenPanel`/`NSSavePanel` + `PDFKit.PDFView` + `AVFoundation` + `LocalAuthentication`，全部接入真实业务核心。
4. **独立打包、独立路径运行、Swift XCTest 与 macOS Accessibility 树实证验收**。
