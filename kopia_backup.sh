#!/usr/bin/env bash
# Standalone SQLite-safe Kopia backup script for Incremental Reader.
# Can be run manually or scheduled via macOS launchd / cron even when the app is closed.
set -euo pipefail

# 数据目录解析顺序与 App 一致：IR_DATA_DIR > 已有的旧版目录 > 原生 App 默认目录
LEGACY_DATA_DIR="$HOME/Downloads/incremental_reader/data"
NATIVE_DATA_DIR="$HOME/Library/Application Support/com.incrementalreader.native"
if [ -n "${IR_DATA_DIR:-}" ]; then
  DATA_DIR="$IR_DATA_DIR"
elif [ -f "$LEGACY_DATA_DIR/reader.db" ]; then
  DATA_DIR="$LEGACY_DATA_DIR"
else
  DATA_DIR="$NATIVE_DATA_DIR"
fi
DB_PATH="$DATA_DIR/reader.db"
STAGING_DIR="$DATA_DIR/kopia_staging"
KOPIA_BIN="${KOPIA_BIN:-$(command -v kopia || echo /opt/homebrew/bin/kopia)}"

if [ ! -x "$KOPIA_BIN" ]; then
  echo "[Error] 未找到 kopia 可执行文件，请先安装 (brew install kopia) 或设置 KOPIA_BIN。"
  exit 1
fi
if [ ! -f "$DB_PATH" ]; then
  echo "[Error] 未找到数据库：$DB_PATH"
  exit 1
fi

mkdir -p "$STAGING_DIR"

echo "[1/3] Creating WAL-safe SQLite online backup..."
sqlite3 "$DB_PATH" ".timeout 5000" ".backup '$STAGING_DIR/reader.db'"

if [ -f "$DATA_DIR/rwkv_state.bin" ]; then
  cp -f "$DATA_DIR/rwkv_state.bin" "$STAGING_DIR/rwkv_state.bin"
fi

if [ -d "$DATA_DIR/media" ]; then
  echo "[2/3] Syncing media directory..."
  rsync -a --delete "$DATA_DIR/media/" "$STAGING_DIR/media/" 2>/dev/null || cp -R "$DATA_DIR/media" "$STAGING_DIR/"
fi

echo "[3/3] Creating Kopia snapshot..."
"$KOPIA_BIN" snapshot create "$STAGING_DIR" --description "Incremental Reader Scheduled Safe Backup"
echo "✓ Kopia backup completed."
