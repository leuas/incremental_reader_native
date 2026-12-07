# Incremental Reader

[English](README.md) · [简体中文](README.zh-CN.md)

A fully native macOS app (SwiftUI + AppKit + Rust) for incremental reading and spaced-repetition scheduling on Apple Silicon. No Electron/Tauri, no web frontend stack, no Python runtime. Review scheduling is powered by an on-device RWKV model.

## Features

- **Rust core (`ir_core`)**: a static library with a C99 RWKV-Big inference engine (fp32, Apple Accelerate), a SQLite store (WAL + FTS5 full-text search, rolling online backups), dynamic target retention, topic spreading and adaptive intervals. It is linked into the Swift app through a thread-safe C ABI.
- **Native macOS UI**: three-pane `NavigationSplitView`, an `NSOutlineView` knowledge tree (drag-and-drop reordering, tested with 18,000+ nodes), and a `WKWebView` rich-text reader that serves local images through a custom `irmedia://` scheme.
- **Typography controls ("Aa")**: fonts, size (`⌘+` / `⌘-` / `⌘0`), line height, paragraph spacing, reading width, and light / dark / follow-system themes.
- **Safe persistence**: data is flushed periodically during reviews and on `⌘Q`; `kopia_backup.sh` makes WAL-safe SQLite snapshots for [Kopia](https://kopia.io).
- **Reuses existing data**: if you have a database from an earlier version at `~/Downloads/incremental_reader/data/reader.db`, it is picked up automatically.

## User guide

A guide to the reading workflow, keyboard shortcuts, settings and backups is available in Chinese: [USER_GUIDE.zh-CN.md](USER_GUIDE.zh-CN.md).

## Requirements

- Apple Silicon (arm64) Mac
- macOS 13.3 or later

## Install

1. Download `IncrementalReader-3.0.0-macos-arm64.zip` from the [Releases](https://github.com/leuas/incremental_reader_native/releases) page and unzip it.
2. Move `Incremental Reader.app` to `/Applications`.
3. The app is ad-hoc signed and not notarized, so macOS will block the first launch. Open **System Settings → Privacy & Security** and click **Open Anyway**, or run:
   ```bash
   xattr -dr com.apple.quarantine "/Applications/Incremental Reader.app"
   ```
4. Install the RWKV model (see below) the first time you launch the app.

## First launch: install the RWKV Big Instant-Only model

Incremental Reader needs the **RWKV Big Instant-Only** model to schedule reviews. The model is **not bundled** with the app. Until you point the app at it, the main window shows a setup screen instead of your collection.

1. Download `rwkv-big-instant-only.zip` (about 30 MB) from the [RWKV family release `rwkv-family-2026-11-28`](https://github.com/JSchoreels/anki-rwkv/releases/tag/rwkv-family-2026-11-28) of [JSchoreels/anki-rwkv](https://github.com/JSchoreels/anki-rwkv).
   - Optional integrity check: `shasum -a 256 rwkv-big-instant-only.zip` should print `808c9ee59baaa5e3327fcbc88223633b0b25d70737e39c33d9af02005e696472`.
2. Unzip it. You get a folder named `rwkv-big-instant-only` that contains `architecture.json` and `weights.f32.bin`.
3. Launch Incremental Reader. On the setup screen, click the model-folder button (labelled "选择 rwkv-big-instant-only 模型文件夹…", i.e. "Choose the rwkv-big-instant-only model folder…") and select the unzipped `rwkv-big-instant-only` folder, the one that directly contains `weights.f32.bin`.

After the engine has loaded the weights, the app is ready to use. Your choice is saved to a `.env` file in the app data folder (`~/Library/Application Support/com.incrementalreader.native`), so you only do this once.

Only the **Big Instant-Only** package has been tested with this app. Other packages from the same release (Small, Tiny, two-head) are not supported.

### Automatic detection

If you do not want to pick the folder by hand, put it in one of these places and the app finds it on launch:

- the path in the `RWKV_MODEL_DIR` environment variable or in a `.env` file in the app data folder (`~/Library/Application Support/com.incrementalreader.native/.env`)
- `~/Downloads/rwkv-big-instant-only`
- `~/rwkv-big-instant-only`

### Model license

The model weights are **not** covered by this repository's license. They are published by the RWKV family project under their own [weights notice](https://github.com/JSchoreels/anki-rwkv/releases/tag/rwkv-family-2026-11-28): they were trained on Anki review data (anki-revlogs-10k), and are for personal and research use only unless Anki grants permission otherwise. This is why the weights are not shipped with Incremental Reader. Read the notice before using the model.

## Build from source

Requirements: Rust (`rustup`) with the `aarch64-apple-darwin` target, and the Xcode Command Line Tools.

```bash
rustup target add aarch64-apple-darwin
xcode-select --install   # if not installed yet

git clone https://github.com/leuas/incremental_reader_native.git
cd incremental_reader_native
bash build_native_mac.sh
open "Incremental Reader.app"
```

Build outputs (`Incremental Reader.app`, `ir_core/target/`, `macos-app/.build/`) are not tracked by Git. The build script targets macOS 13.3, ad-hoc signs the bundle, and stops any running `IncrementalReader` process before replacing the app.

### Tests

```bash
cd ir_core && cargo test --release
```

## Repository layout

| Path | Description |
| --- | --- |
| `ir_core/` | Rust static library + C99 RWKV-Big engine, exposed through a C ABI (`include/ir_core.h`) |
| `macos-app/` | SwiftUI + AppKit app sources (`Package.swift` is available for SwiftPM) |
| `build_native_mac.sh` | One-step build script (cargo + swiftc + `.app` bundle) |
| `kopia_backup.sh` | Standalone WAL-safe SQLite backup script for Kopia |

> `macos-app/Sources/CIrCore/ir_core.h` is a copy of `ir_core/include/ir_core.h`. Keep them in sync when you change the C ABI.

## Backups

```bash
bash kopia_backup.sh
```

The script looks for your data in `$IR_DATA_DIR`, then in `~/Downloads/incremental_reader/data` (if it contains `reader.db`), then in `~/Library/Application Support/com.incrementalreader.native`. It requires `kopia` (`brew install kopia`) and `sqlite3`.
