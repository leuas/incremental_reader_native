# Incremental Reader · Pure Native macOS (SwiftUI + AppKit + Rust `ir_core`)

零 Tauri、零 React、零 Python 的纯原生 Apple Silicon macOS 渐进阅读与记忆调度软件。

## 架构亮点
- **纯 Rust 静态库 `ir_core` (`libir_core.a`)**：完整抽离已验证的 C99 `rwkv-big-instant-only`（全量 `fp32` + Apple Accelerate）、SQLite WAL + FTS5 全文索引 + 10 份在线滚动备份、动态留存率 $R_{\text{target}}(P)$、同源 Topic 打散与自适应间隔、每 50 次复习自动落盘，通过 `Mutex` 保护的线程安全 C-ABI 静态链接进 Swift 主程序。
- **纯原生 macOS 体验（SwiftUI + AppKit）**：
  - 原生三栏 `NavigationSplitView` + 统一 `NSToolbar` + 毛玻璃 120Hz `NSOutlineView` 知识树（18,401+ 节点丝滑展开、3 段式拖拽排序、Dismiss 灰显）。
  - 透明 `WKWebView` 富文本渲染层 + 自定义 `irmedia://` `WKURLSchemeHandler` 映射 `data/media/` 本地图片（绝不裂图）。
  - **「Aa 排版与窗口」自由定制**：精选字体 + `NSFontPanel` 任意系统字体、字号（`⌘+`/`⌘-`/`⌘0`）、行高、段距、阅读宽度（滑块 + 卡片左右边缘鼠标拖拽调宽 + 一键铺满）、卡片最小高度与 Padding、暖纸色/跟随系统/暖暗纸主题。
  - 原生 `NSEvent` 物理键码监听（彻底告别 Option 特殊字符与输入法冲突），`NSApplicationDelegate.applicationWillTerminate` 保障 `⌘Q` 原子落盘。
- **无缝复用已有数据**：自动识别你之前导入的 `~/Downloads/incremental_reader/data/reader.db` 与 `.env` 模型目录，无需重新导入。

## 系统要求
- Apple Silicon (arm64) Mac，macOS 13.3+
- Rust 工具链（`rustup`），并添加目标：`rustup target add aarch64-apple-darwin`
- Xcode Command Line Tools（`xcode-select --install`）

## 构建 `.app`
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
