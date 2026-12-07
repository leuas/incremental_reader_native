# Incremental Reader · Pure Native macOS (SwiftUI + AppKit + Rust `ir_core`)

[English](README.md) · [简体中文](README.zh-CN.md)

零 Tauri、零 React、零 Python 的纯原生 Apple Silicon macOS 渐进阅读与记忆调度软件。

## 架构亮点
- **纯 Rust 静态库 `ir_core` (`libir_core.a`)**：完整抽离已验证的 C99 `rwkv-big-instant-only`（全量 `fp32` + Apple Accelerate）、SQLite WAL + FTS5 全文索引 + 10 份在线滚动备份、动态留存率 $R_{\text{target}}(P)$、同源 Topic 打散与自适应间隔、每 50 次复习自动落盘，通过 `Mutex` 保护的线程安全 C-ABI 静态链接进 Swift 主程序。
- **纯原生 macOS 体验（SwiftUI + AppKit）**：
  - 原生三栏 `NavigationSplitView` + 统一 `NSToolbar` + 毛玻璃 120Hz `NSOutlineView` 知识树（18,401+ 节点丝滑展开、3 段式拖拽排序、Dismiss 灰显）。
  - 透明 `WKWebView` 富文本渲染层 + 自定义 `irmedia://` `WKURLSchemeHandler` 映射 `data/media/` 本地图片（绝不裂图）。
  - **「Aa 排版与窗口」自由定制**：精选字体 + `NSFontPanel` 任意系统字体、字号（`⌘+`/`⌘-`/`⌘0`）、行高、段距、阅读宽度（滑块 + 卡片左右边缘鼠标拖拽调宽 + 一键铺满）、卡片最小高度与 Padding、暖纸色/跟随系统/暖暗纸主题。
  - 原生 `NSEvent` 物理键码监听（彻底告别 Option 特殊字符与输入法冲突），`NSApplicationDelegate.applicationWillTerminate` 保障 `⌘Q` 原子落盘。
- **无缝复用已有数据**：自动识别你之前导入的 `~/Downloads/incremental_reader/data/reader.db` 与 `.env` 模型目录，无需重新导入。

## 使用指南

工作流、快捷键、推荐设置与备份说明见 [USER_GUIDE.zh-CN.md](USER_GUIDE.zh-CN.md)。

## 系统要求
- Apple Silicon (arm64) Mac，macOS 13.3+
- Rust 工具链（`rustup`），并添加目标：`rustup target add aarch64-apple-darwin`
- Xcode Command Line Tools（`xcode-select --install`）

## 首次使用：安装 RWKV Big Instant-Only 模型

应用需要 **RWKV Big Instant-Only** 模型才能调度复习，模型**不随应用分发**。未指定模型前，主窗口只会显示设置页面。

1. 从 [JSchoreels/anki-rwkv](https://github.com/JSchoreels/anki-rwkv) 的 [`rwkv-family-2026-11-28` 发布页](https://github.com/JSchoreels/anki-rwkv/releases/tag/rwkv-family-2026-11-28) 下载 `rwkv-big-instant-only.zip`（约 30 MB）。可用 `shasum -a 256` 校验，应为 `808c9ee59baaa5e3327fcbc88223633b0b25d70737e39c33d9af02005e696472`。
2. 解压得到 `rwkv-big-instant-only` 文件夹（内含 `architecture.json` 与 `weights.f32.bin`）。
3. 打开应用，在设置页点击「选择 rwkv-big-instant-only 模型文件夹…」，选中直接包含 `weights.f32.bin` 的那个文件夹。选择会被记住，只需设置一次。

也可放在以下位置，启动时自动识别：环境变量 `RWKV_MODEL_DIR`（或应用数据目录 `~/Library/Application Support/com.incrementalreader.native/.env`）、`~/Downloads/rwkv-big-instant-only`、`~/rwkv-big-instant-only`。

只测试过 Big Instant-Only 包，同一发布页的 Small / Tiny / two-head 包不受支持。

**模型许可：** 权重不属于本仓库的许可范围，按其 [权重声明](https://github.com/JSchoreels/anki-rwkv/releases/tag/rwkv-family-2026-11-28) 仅限个人与研究使用（训练数据为 Anki 复习记录 anki-revlogs-10k），因此不随应用分发。请先阅读该声明。

## 安装预编译版本

从 [Releases](https://github.com/leuas/incremental_reader_native/releases) 下载 `IncrementalReader-3.0.0-macos-arm64.zip`，解压后拖入「应用程序」。应用为 ad-hoc 签名、未经公证，首次打开请在「系统设置 → 隐私与安全性」点击「仍要打开」，或执行 `xattr -dr com.apple.quarantine "/Applications/Incremental Reader.app"`。

## 从源码构建 `.app`
```bash
git clone https://github.com/leuas/incremental_reader_native.git
cd incremental_reader_native
bash build_native_mac.sh
open "Incremental Reader.app"
```
构建产物（`Incremental Reader.app`、`ir_core/target/`、`macos-app/.build/`）不纳入版本控制。
应用使用 ad-hoc 签名，首次打开可能需要在「系统设置 → 隐私与安全性」中放行。

## 测试
```bash
cd ir_core && cargo test --release
```

## 目录结构
| 路径 | 说明 |
| --- | --- |
| `ir_core/` | Rust 静态库 + C99 RWKV-Big 引擎，导出 C-ABI（头文件 `include/ir_core.h`） |
| `macos-app/` | SwiftUI + AppKit 应用源码（`Package.swift` 可供 SwiftPM 使用） |
| `build_native_mac.sh` | 一键构建脚本（cargo + swiftc + 打包 `.app`） |
| `kopia_backup.sh` | 独立的 SQLite 安全 Kopia 备份脚本 |

> `macos-app/Sources/CIrCore/ir_core.h` 是 `ir_core/include/ir_core.h` 的副本，修改 C-ABI 后需同步。
