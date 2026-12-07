#!/usr/bin/env bash
set -euo pipefail

# Keep Rust/C objects in sync with Info.plist LSMinimumSystemVersion and the swiftc target.
export MACOSX_DEPLOYMENT_TARGET=13.3

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
IR_CORE_DIR="$ROOT_DIR/ir_core"
MAC_APP_DIR="$ROOT_DIR/macos-app"
APP_OUT="$ROOT_DIR/Incremental Reader.app"

echo "=== Incremental Reader · Pure Native macOS (SwiftUI + AppKit + Rust ir_core) ==="

if ! command -v cargo >/dev/null 2>&1; then
  echo "[Error] 未检测到 Rust (cargo)。请先安装 rustup。"
  exit 1
fi
if ! command -v swiftc >/dev/null 2>&1; then
  echo "[Error] 未检测到 Swift 工具链。请先运行 xcode-select --install。"
  exit 1
fi

echo "[Step 1/4] Building pure Rust + C99 RWKV-Big static library (ir_core, arm64 release)..."
cd "$IR_CORE_DIR"
cargo build --release --target aarch64-apple-darwin

echo "[Step 2/4] Compiling SwiftUI + AppKit native macOS executable via swiftc..."
mkdir -p "$MAC_APP_DIR/.build/release"
BIN_PATH="$MAC_APP_DIR/.build/release/IncrementalReader"
SDK_PATH="$(xcrun --show-sdk-path)"
SWIFT_FILES=()
while IFS= read -r f; do
  SWIFT_FILES+=("$f")
done < <(find "$MAC_APP_DIR/Sources/IncrementalReader" -name "*.swift" | sort)

swiftc -O \
  -target arm64-apple-macosx13.3 \
  -sdk "$SDK_PATH" \
  -parse-as-library \
  -import-objc-header "$IR_CORE_DIR/include/ir_core.h" \
  -L "$IR_CORE_DIR/target/aarch64-apple-darwin/release" \
  -L "$IR_CORE_DIR/target/release" \
  -lir_core -lz \
  -framework Accelerate -framework AppKit -framework WebKit -framework SwiftUI -framework CoreGraphics \
  "${SWIFT_FILES[@]}" \
  -o "$BIN_PATH"

echo "[Step 3/4] Generating macOS AppIcon.icns..."
ICONSET_DIR="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET_DIR"
SRC_PNG="$MAC_APP_DIR/Resources/AppIcon.png"
if [ -f "$SRC_PNG" ] && command -v sips >/dev/null 2>&1 && command -v iconutil >/dev/null 2>&1; then
  sips -z 16 16     "$SRC_PNG" --out "$ICONSET_DIR/icon_16x16.png" >/dev/null
  sips -z 32 32     "$SRC_PNG" --out "$ICONSET_DIR/icon_16x16@2x.png" >/dev/null
  sips -z 32 32     "$SRC_PNG" --out "$ICONSET_DIR/icon_32x32.png" >/dev/null
  sips -z 64 64     "$SRC_PNG" --out "$ICONSET_DIR/icon_32x32@2x.png" >/dev/null
  sips -z 128 128   "$SRC_PNG" --out "$ICONSET_DIR/icon_128x128.png" >/dev/null
  sips -z 256 256   "$SRC_PNG" --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
  sips -z 256 256   "$SRC_PNG" --out "$ICONSET_DIR/icon_256x256.png" >/dev/null
  sips -z 512 512   "$SRC_PNG" --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
  sips -z 512 512   "$SRC_PNG" --out "$ICONSET_DIR/icon_512x512.png" >/dev/null
  cp "$SRC_PNG" "$ICONSET_DIR/icon_512x512@2x.png"
  iconutil -c icns "$ICONSET_DIR" -o "$MAC_APP_DIR/Resources/AppIcon.icns" || true
fi

echo "[Step 4/4] Assembling Incremental Reader.app bundle..."
pkill -x IncrementalReader 2>/dev/null || true
rm -rf "$APP_OUT"
mkdir -p "$APP_OUT/Contents/MacOS" "$APP_OUT/Contents/Resources"
cp "$BIN_PATH" "$APP_OUT/Contents/MacOS/IncrementalReader"
chmod +x "$APP_OUT/Contents/MacOS/IncrementalReader"
cp "$MAC_APP_DIR/Resources/Info.plist" "$APP_OUT/Contents/Info.plist"
if [ -f "$MAC_APP_DIR/Resources/AppIcon.icns" ]; then
  cp "$MAC_APP_DIR/Resources/AppIcon.icns" "$APP_OUT/Contents/Resources/AppIcon.icns"
fi

codesign --force --deep --sign - "$APP_OUT" 2>/dev/null || true

echo ""
echo "================================================================"
echo "✅ 纯原生 macOS 桌面应用编译完成："
echo "   $APP_OUT"
echo ""
echo "直接打开运行："
echo "   open \"$APP_OUT\""
echo "================================================================"
