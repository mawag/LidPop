#!/usr/bin/env bash
# 构建并打包 LidPop.app：
#   1. 按目标架构编译 Rust lidpop-ffi（staticlib + cdylib），lipo 合成一个静态库
#   2. 生成 UniFFI Swift 绑定与 C 头文件 / modulemap
#   3. SwiftPM 按架构逐个编译 LidPopApp 并静态链接 liblidpop_ffi.a，lipo 合成一个可执行文件
#   4. 组装 target/LidPop.app（同步 Cargo.toml 版本号）并做 ad-hoc 签名
#
# 默认只编本机架构，开发时快一些；加 --universal 同时编 arm64 和 x86_64（Release 用这个）。

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PROFILE="release"
CARGO_FLAGS="--release"
SWIFT_CONFIG="release"
UNIVERSAL=0

for arg in "$@"; do
  case "$arg" in
    --debug)
      PROFILE="debug"
      CARGO_FLAGS=""
      SWIFT_CONFIG="debug"
      ;;
    --universal)
      UNIVERSAL=1
      ;;
    -h|--help)
      echo "用法: ./scripts/build-macos.sh [--debug] [--universal]"
      echo "  --debug      debug 构建，编译更快"
      echo "  --universal  同时编 arm64 和 x86_64，产出通用二进制（Apple 芯片和 Intel 都能跑）"
      exit 0
      ;;
    *)
      echo "未知参数: $arg" >&2
      exit 1
      ;;
  esac
done

# Swift 的架构名 → Rust 的 target triple
rust_triple() {
  case "$1" in
    arm64) echo "aarch64-apple-darwin" ;;
    x86_64) echo "x86_64-apple-darwin" ;;
    *) echo "不支持的架构: $1" >&2; exit 1 ;;
  esac
}

HOST_ARCH="$(uname -m)"
if [[ "$UNIVERSAL" -eq 1 ]]; then
  ARCHS=(arm64 x86_64)
else
  ARCHS=("$HOST_ARCH")
fi

echo ">>> [1/4] 编译 Rust lidpop-ffi ($PROFILE, ${ARCHS[*]})..."
FAT_DIR="$ROOT/target/$PROFILE-fat"
mkdir -p "$FAT_DIR"
RUST_LIBS=()
for arch in "${ARCHS[@]}"; do
  triple="$(rust_triple "$arch")"
  # 交叉编译需要对应的 target，rust-toolchain.toml 里已声明，rustup 一般会自动装好
  # shellcheck disable=SC2086 # CARGO_FLAGS 为空时不能带引号
  cargo build $CARGO_FLAGS -p lidpop-ffi --target "$triple" --manifest-path "$ROOT/Cargo.toml"
  RUST_LIBS+=("$ROOT/target/$triple/$PROFILE/liblidpop_ffi.a")
done
# 只有一个架构时 lipo 也能用，统一走这一条路
lipo -create "${RUST_LIBS[@]}" -output "$FAT_DIR/liblidpop_ffi.a"

# 绑定代码和架构无关，用本机架构的 dylib 生成即可（ARCHS 里一定有本机架构）
LIB_DIR="$ROOT/target/$(rust_triple "$HOST_ARCH")/$PROFILE"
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

cp "$FAT_DIR/liblidpop_ffi.a" "$MAC_DIR/Libs/liblidpop_ffi.a"
cp "$GEN_DIR/lidpop_ffi.swift" "$MAC_DIR/Sources/LidPopFFI/lidpop_ffi.swift"
cp "$GEN_DIR/lidpop_ffiFFI.h" "$MAC_DIR/Sources/LidPopFFIHeaders/lidpop_ffiFFI.h"
cp "$GEN_DIR/lidpop_ffiFFI.modulemap" "$MAC_DIR/Sources/LidPopFFIHeaders/module.modulemap"

echo ">>> [3/4] SwiftPM 编译 LidPopApp ($SWIFT_CONFIG, ${ARCHS[*]})..."
mkdir -p "$ROOT/target/swift-module-cache"
SWIFT_BINS=()
for arch in "${ARCHS[@]}"; do
  (
    cd "$MAC_DIR"
    CLANG_MODULE_CACHE_PATH="$ROOT/target/swift-module-cache" \
    swift build -c "$SWIFT_CONFIG" --arch "$arch" \
      --disable-sandbox \
      -Xcc -fmodules-cache-path="$ROOT/target/swift-module-cache" \
      -Xswiftc -module-cache-path -Xswiftc "$ROOT/target/swift-module-cache"
  )
  # 新版 SwiftPM 不同架构会输出到同一个目录，编完马上拷走，不然下一轮会覆盖
  bin_path="$(cd "$MAC_DIR" && swift build -c "$SWIFT_CONFIG" --arch "$arch" --show-bin-path)"
  cp "$bin_path/LidPopApp" "$FAT_DIR/LidPopApp-$arch"
  SWIFT_BINS+=("$FAT_DIR/LidPopApp-$arch")
done
SWIFT_BIN="$FAT_DIR/LidPopApp"
lipo -create "${SWIFT_BINS[@]}" -output "$SWIFT_BIN"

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

echo ">>> 打包完成: ${APP}（架构: $(lipo -archs "$APP/Contents/MacOS/LidPopApp")）"
echo ">>> 启动方式: open \"$APP\""
