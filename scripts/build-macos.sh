#!/usr/bin/env bash
# 构建并打包 LidPop.app：
#   1. 编译 Rust lidpop-ffi（staticlib + cdylib）
#   2. 生成 UniFFI Swift 绑定与 C 头文件 / modulemap
#   3. SwiftPM 编译 LidPopApp 并静态链接 liblidpop_ffi.a
#   4. 组装 target/LidPop.app（同步 Cargo.toml 版本号）并做 ad-hoc 签名

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROFILE="release"
CARGO_FLAGS="--release"
SWIFT_CONFIG="release"

for arg in "$@"; do
  case "$arg" in
    --debug)
      PROFILE="debug"
      CARGO_FLAGS=""
      SWIFT_CONFIG="debug"
      ;;
    -h|--help)
      echo "用法: ./scripts/build-macos.sh [--debug]"
      exit 0
      ;;
    *)
      echo "未知参数: $arg" >&2
      exit 1
      ;;
  esac
done

echo ">>> [1/4] 编译 Rust lidpop-ffi ($PROFILE)..."
cargo build $CARGO_FLAGS -p lidpop-ffi --manifest-path "$ROOT/Cargo.toml"

LIB_DIR="$ROOT/target/$PROFILE"
GEN_DIR="$ROOT/target/uniffi-generated"
rm -rf "$GEN_DIR"
mkdir -p "$GEN_DIR"

echo ">>> [2/4] 生成 UniFFI Swift 绑定..."
cargo run -p lidpop-ffi --bin uniffi-bindgen --manifest-path "$ROOT/Cargo.toml" -- \
  generate --library "$LIB_DIR/liblidpop_ffi.dylib" \
  --language swift \
  --out-dir "$GEN_DIR"

MAC_DIR="$ROOT/platforms/macos"
mkdir -p "$MAC_DIR/Libs" "$MAC_DIR/Sources/LidPopFFI" "$MAC_DIR/Sources/LidPopFFIHeaders"

cp "$LIB_DIR/liblidpop_ffi.a" "$MAC_DIR/Libs/liblidpop_ffi.a"
cp "$GEN_DIR/lidpop_ffi.swift" "$MAC_DIR/Sources/LidPopFFI/lidpop_ffi.swift"
cp "$GEN_DIR/lidpop_ffiFFI.h" "$MAC_DIR/Sources/LidPopFFIHeaders/lidpop_ffiFFI.h"
cp "$GEN_DIR/lidpop_ffiFFI.modulemap" "$MAC_DIR/Sources/LidPopFFIHeaders/module.modulemap"

echo ">>> [3/4] SwiftPM 编译 LidPopApp ($SWIFT_CONFIG)..."
mkdir -p "$ROOT/target/swift-module-cache"
(
  cd "$MAC_DIR"
  CLANG_MODULE_CACHE_PATH="$ROOT/target/swift-module-cache" \
  swift build -c "$SWIFT_CONFIG" \
    --disable-sandbox \
    -Xcc -fmodules-cache-path="$ROOT/target/swift-module-cache" \
    -Xswiftc -module-cache-path -Xswiftc "$ROOT/target/swift-module-cache"
)

SWIFT_BIN="$MAC_DIR/.build/$SWIFT_CONFIG/LidPopApp"
APP="$ROOT/target/LidPop.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$SWIFT_BIN" "$APP/Contents/MacOS/LidPopApp"
cp "$MAC_DIR/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$MAC_DIR/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"

# 从 Cargo.toml 读取统一版本号写入 Info.plist
APP_VERSION="$(sed -n 's/^version = "\([^"]*\)"/\1/p' "$ROOT/Cargo.toml" | head -n 1)"
if [[ -n "$APP_VERSION" ]]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$APP/Contents/Info.plist"
fi

echo ">>> [4/4] ad-hoc 签名 LidPop.app..."
codesign --force --deep --sign - "$APP"

echo ">>> 打包完成: $APP"
echo ">>> 启动方式: open \"$APP\""
