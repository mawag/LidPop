#!/usr/bin/env bash
# 统一的 macOS 构建与发行打包脚本：
#   - 构建 LidPop.app（Rust lidpop-ffi + UniFFI Swift 绑定 + SwiftPM + ad-hoc 签名）
#   - 按需产出拖拽安装 DMG、Zip 压缩包以及 SHA256 校验文件
#   - 按需构建面向普通用户的独立单文件采集 CLI：lidpop-capture（零外部依赖，可发通用二进制）
#
# 常用方式：
#   ./scripts/build-macos.sh                     # 本机架构 release LidPop.app
#   ./scripts/build-macos.sh --debug             # 本机架构 debug LidPop.app（开发调试快）
#   ./scripts/build-macos.sh --dmg               # 本机架构 .app + DMG
#   ./scripts/build-macos.sh --capture           # 仅编译单文件采集 CLI（target/lidpop-capture）
#   ./scripts/build-macos.sh --universal --capture # 编译通用版单文件采集 CLI
#   ./scripts/build-macos.sh --release           # 一键出齐 Release 全部产物（App/DMG/Zip/Capture/SHA256）
#   ./scripts/build-macos.sh --skip-build --dmg  # 直接把已有 target/LidPop.app 打成 DMG

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/target/LidPop.app"
VOLNAME="LidPop"
STAGING="$ROOT/target/dmg-staging"
MOUNT_DIR=""

PROFILE="release"
CARGO_FLAGS="--release"
SWIFT_CONFIG="release"
UNIVERSAL=0
BUILD_APP=1
BUILD_DMG=0
BUILD_ZIP=0
BUILD_CAPTURE=0
GEN_SHA256=0
SKIP_BUILD=0
REGEN_ICON=0
IS_RELEASE_PRESET=0

usage() {
  cat <<'EOF'
用法: ./scripts/build-macos.sh [选项...]

构建选项：
  --debug        debug 构建，编译更快
  --universal    同时编译 arm64 和 x86_64，产出通用二进制（Apple 芯片和 Intel 都能跑）
  --icon         构建前先从 AppIcon.svg 重新生成 AppIcon.icns
  --skip-build   跳过 LidPop.app 编译，直接对已有 target/LidPop.app 执行打包步骤

打包选项：
  --dmg          产出拖拽安装镜像 target/LidPop-macos-<架构>.dmg 并校验
  --zip          产出压缩包 target/LidPop-macos-<架构>.zip
  --capture      构建独立单文件耳机协议采集 CLI（target/lidpop-capture-macos-<架构>）
                 单独使用时只编采集 CLI，不编 LidPop.app
  --sha256       为产出的 DMG / Zip / Capture 二进制生成 .sha256 校验文件
  --release      发行版预设，等价于全量构建 App + --universal --dmg --zip --capture --sha256

示例：
  ./scripts/build-macos.sh                        # 只编本机 release App
  ./scripts/build-macos.sh --debug                # 只编本机 debug App
  ./scripts/build-macos.sh --universal --dmg      # 编通用版并打 DMG
  ./scripts/build-macos.sh --capture              # 只编本机单文件采集 CLI（约 2 秒）
  ./scripts/build-macos.sh --universal --capture  # 编通用版单文件采集 CLI
  ./scripts/build-macos.sh --release              # 一键出齐 Release 全部产物
  ./scripts/build-macos.sh --skip-build --dmg     # 用现有 target/LidPop.app 重打 DMG
EOF
}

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
    --dmg)
      BUILD_DMG=1
      ;;
    --zip)
      BUILD_ZIP=1
      ;;
    --capture)
      BUILD_CAPTURE=1
      ;;
    --sha256)
      GEN_SHA256=1
      ;;
    --release)
      IS_RELEASE_PRESET=1
      UNIVERSAL=1
      BUILD_APP=1
      BUILD_DMG=1
      BUILD_ZIP=1
      BUILD_CAPTURE=1
      GEN_SHA256=1
      ;;
    --skip-build)
      SKIP_BUILD=1
      ;;
    --icon)
      REGEN_ICON=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "未知参数: $arg（运行 --help 查看用法）" >&2
      exit 1
      ;;
  esac
done

if [[ "$IS_RELEASE_PRESET" -eq 1 && "$PROFILE" == "debug" ]]; then
  echo "参数冲突: --release 不能和 --debug 同时使用" >&2
  exit 1
fi

# 如果用户只传了 --capture（没传 --dmg/--zip/--release/--icon），跳过 LidPop.app 编译，加快单工具构建
if [[ "$BUILD_CAPTURE" -eq 1 && "$IS_RELEASE_PRESET" -eq 0 && "$BUILD_DMG" -eq 0 && "$BUILD_ZIP" -eq 0 && "$REGEN_ICON" -eq 0 ]]; then
  BUILD_APP=0
fi

if [[ "$SKIP_BUILD" -eq 1 ]]; then
  BUILD_APP=0
  if [[ "$BUILD_DMG" -eq 0 && "$BUILD_ZIP" -eq 0 && "$BUILD_CAPTURE" -eq 0 && "$GEN_SHA256" -eq 0 ]]; then
    echo "使用了 --skip-build，但未指定 --dmg / --zip / --capture / --sha256，没有任何事情可做" >&2
    exit 1
  fi
fi

# 不管成功还是中途失败，都把 DMG 挂载点和临时目录收拾掉
cleanup() {
  if [[ -n "$MOUNT_DIR" ]]; then
    hdiutil detach "$MOUNT_DIR" -quiet >/dev/null 2>&1 || hdiutil detach "$MOUNT_DIR" -force -quiet >/dev/null 2>&1 || true
    rmdir "$MOUNT_DIR" 2>/dev/null || true
  fi
  rm -rf "$STAGING"
}
trap cleanup EXIT

# Swift 的架构名 → Rust 的 target triple
rust_triple() {
  case "$1" in
    arm64) echo "aarch64-apple-darwin" ;;
    x86_64) echo "x86_64-apple-darwin" ;;
    *) echo "不支持的架构: $1" >&2; exit 1 ;;
  esac
}

# 根据可执行文件内实际包含的架构返回产物后缀（universal / arm64 / x86_64）
detect_bin_arch_suffix() {
  local bin="$1"
  if [[ ! -f "$bin" ]]; then
    echo "找不到可执行文件: $bin" >&2
    exit 1
  fi
  local archs
  archs="$(lipo -archs "$bin")"
  if [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]]; then
    echo "universal"
  elif [[ "$archs" == "arm64" || "$archs" == "x86_64" ]]; then
    echo "$archs"
  else
    echo "无法识别的架构组合: $archs" >&2
    exit 1
  fi
}

build_app() {
  if [[ "$REGEN_ICON" -eq 1 ]]; then
    echo ">>> [图标] 重新生成 AppIcon.icns..."
    "$ROOT/scripts/generate-app-icon.sh"
  fi

  local host_arch
  host_arch="$(uname -m)"
  local archs=()
  if [[ "$UNIVERSAL" -eq 1 ]]; then
    archs=(arm64 x86_64)
  else
    archs=("$host_arch")
  fi

  echo ">>> [编译 1/4] 编译 Rust lidpop-ffi ($PROFILE, ${archs[*]})..."
  local fat_dir="$ROOT/target/$PROFILE-fat"
  mkdir -p "$fat_dir"
  local rust_libs=()
  local arch triple
  for arch in "${archs[@]}"; do
    triple="$(rust_triple "$arch")"
    # 交叉编译需要对应的 target，rust-toolchain.toml 里已声明，rustup 一般会自动装好
    # shellcheck disable=SC2086 # CARGO_FLAGS 为空时不能带引号
    cargo build $CARGO_FLAGS -p lidpop-ffi --target "$triple" --manifest-path "$ROOT/Cargo.toml"
    rust_libs+=("$ROOT/target/$triple/$PROFILE/liblidpop_ffi.a")
  done
  # 只有一个架构时 lipo 也能用，统一走这一条路
  lipo -create "${rust_libs[@]}" -output "$fat_dir/liblidpop_ffi.a"

  # 绑定代码和架构无关，用本机架构的 dylib 生成即可（archs 里一定包含本机架构）
  local host_triple lib_dir
  host_triple="$(rust_triple "$host_arch")"
  lib_dir="$ROOT/target/$host_triple/$PROFILE"
  local gen_dir="$ROOT/target/uniffi-generated"
  rm -rf "$gen_dir"
  mkdir -p "$gen_dir"

  echo ">>> [编译 2/4] 生成 UniFFI Swift 绑定..."
  cargo run -p lidpop-ffi --bin uniffi-bindgen --manifest-path "$ROOT/Cargo.toml" -- \
    generate --library "$lib_dir/liblidpop_ffi.dylib" \
    --language swift \
    --out-dir "$gen_dir"

  local mac_dir="$ROOT/platforms/macos"
  mkdir -p "$mac_dir/Libs" "$mac_dir/Sources/LidPopFFI" "$mac_dir/Sources/LidPopFFIHeaders"

  cp "$fat_dir/liblidpop_ffi.a" "$mac_dir/Libs/liblidpop_ffi.a"
  cp "$gen_dir/lidpop_ffi.swift" "$mac_dir/Sources/LidPopFFI/lidpop_ffi.swift"
  cp "$gen_dir/lidpop_ffiFFI.h" "$mac_dir/Sources/LidPopFFIHeaders/lidpop_ffiFFI.h"
  cp "$gen_dir/lidpop_ffiFFI.modulemap" "$mac_dir/Sources/LidPopFFIHeaders/module.modulemap"

  echo ">>> [编译 3/4] SwiftPM 编译 LidPopApp ($SWIFT_CONFIG, ${archs[*]})..."
  mkdir -p "$ROOT/target/swift-module-cache"
  local swift_bins=()
  local bin_path
  for arch in "${archs[@]}"; do
    (
      cd "$mac_dir"
      CLANG_MODULE_CACHE_PATH="$ROOT/target/swift-module-cache" \
      swift build -c "$SWIFT_CONFIG" --arch "$arch" \
        --disable-sandbox \
        -Xcc -fmodules-cache-path="$ROOT/target/swift-module-cache" \
        -Xswiftc -module-cache-path -Xswiftc "$ROOT/target/swift-module-cache"
    )
    # 新版 SwiftPM 不同架构会输出到同一个目录，编完马上拷走，不然下一轮会覆盖
    bin_path="$(cd "$mac_dir" && swift build -c "$SWIFT_CONFIG" --arch "$arch" --show-bin-path)"
    cp "$bin_path/LidPopApp" "$fat_dir/LidPopApp-$arch"
    swift_bins+=("$fat_dir/LidPopApp-$arch")
  done

  local swift_bin="$fat_dir/LidPopApp"
  lipo -create "${swift_bins[@]}" -output "$swift_bin"

  rm -rf "$APP"
  mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

  cp "$swift_bin" "$APP/Contents/MacOS/LidPopApp"
  cp "$mac_dir/Resources/Info.plist" "$APP/Contents/Info.plist"
  cp "$mac_dir/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
  if [[ -d "$mac_dir/Resources/Skins" ]]; then
    cp -R "$mac_dir/Resources/Skins" "$APP/Contents/Resources/Skins"
  fi
  for lproj in "$mac_dir"/Resources/*.lproj; do
    if [[ -d "$lproj" ]]; then
      cp -R "$lproj" "$APP/Contents/Resources/"
    fi
  done

  # 从 Cargo.toml 读取统一版本号写入 Info.plist
  local app_version
  app_version="$(sed -n 's/^version = "\([^"]*\)"/\1/p' "$ROOT/Cargo.toml" | head -n 1)"
  if [[ -n "$app_version" ]]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $app_version" "$APP/Contents/Info.plist"
  fi

  echo ">>> [编译 4/4] ad-hoc 签名 LidPop.app..."
  codesign --force --deep --sign - "$APP"

  local built_archs
  built_archs="$(lipo -archs "$APP/Contents/MacOS/LidPopApp")"
  if [[ "$UNIVERSAL" -eq 1 ]]; then
    if [[ " $built_archs " != *" arm64 "* || " $built_archs " != *" x86_64 "* ]]; then
      echo "校验失败: 预期通用二进制，实际架构为: $built_archs" >&2
      exit 1
    fi
  fi
  echo ">>> App 构建完成: ${APP}（架构: ${built_archs}）"
}

build_capture_cli() {
  local src="$ROOT/scripts/lidpop-capture.swift"
  local host_arch
  host_arch="$(uname -m)"
  local archs=()
  local arch_suffix=""
  if [[ "$UNIVERSAL" -eq 1 ]]; then
    archs=(arm64 x86_64)
    arch_suffix="universal"
  else
    archs=("$host_arch")
    arch_suffix="$host_arch"
  fi

  local tmp_dir="$ROOT/target/capture-build"
  mkdir -p "$tmp_dir" "$ROOT/target/swift-module-cache"

  # 将蓝牙权限声明直接内嵌到 Mach-O __TEXT,__info_plist 段，单文件即可正常访问蓝牙框架
  local plist="$tmp_dir/Info.plist"
  cat > "$plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.mawag.lidpop.capture</string>
  <key>CFBundleName</key><string>lidpop-capture</string>
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>LidPop Capture needs Bluetooth access to inspect headphone services and record BLE advertisements. (LidPop 采集工具需要蓝牙权限，用于读取耳机服务信息并录制 BLE 广播。)</string>
</dict>
</plist>
PLIST

  echo ">>> [Capture CLI] 编译单文件采集工具 (${archs[*]})..."
  local bins=()
  local arch
  for arch in "${archs[@]}"; do
    local out_arch="$tmp_dir/lidpop-capture-${arch}"
    swiftc -O \
      -target "${arch}-apple-macos13.0" \
      -module-cache-path "$ROOT/target/swift-module-cache" \
      -framework Foundation -framework CoreBluetooth -framework IOBluetooth -framework CoreAudio -framework AppKit \
      -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$plist" \
      "$src" -o "$out_arch"
    bins+=("$out_arch")
  done

  local out_named="$ROOT/target/lidpop-capture-macos-${arch_suffix}"
  local out_plain="$ROOT/target/lidpop-capture"
  lipo -create "${bins[@]}" -output "$out_named"
  codesign --force --sign - "$out_named" >/dev/null 2>&1
  cp "$out_named" "$out_plain"
  codesign --force --sign - "$out_plain" >/dev/null 2>&1

  local built_archs
  built_archs="$(lipo -archs "$out_named")"
  if [[ "$UNIVERSAL" -eq 1 ]]; then
    if [[ " $built_archs " != *" arm64 "* || " $built_archs " != *" x86_64 "* ]]; then
      echo "校验失败: 预期通用二进制，实际架构为: $built_archs" >&2
      exit 1
    fi
  fi
  echo ">>> Capture CLI 构建完成: ${out_named}（架构: ${built_archs}）"
  echo ">>> 快捷路径: ${out_plain}"
}

package_dmg() {
  local arch_suffix="$1"
  local dmg="$ROOT/target/LidPop-macos-${arch_suffix}.dmg"

  echo ">>> [DMG 1/3] 准备 staging 目录..."
  rm -rf "$STAGING"
  mkdir -p "$STAGING"
  # ditto 会保留扩展属性和签名，比 cp -R 稳妥
  ditto "$APP" "$STAGING/LidPop.app"
  # 必须是指向系统 /Applications 的链接，用户拖进去才落到正确位置
  ln -s /Applications "$STAGING/Applications"

  echo ">>> [DMG 2/3] 生成 DMG..."
  rm -f "$dmg"
  # GitHub 的 macOS runner 上 hdiutil create 偶尔报 Resource busy，失败了重试几次
  local created=0 attempt
  for attempt in 1 2 3; do
    if hdiutil create \
        -volname "$VOLNAME" \
        -srcfolder "$STAGING" \
        -fs HFS+ \
        -format UDZO \
        -ov \
        "$dmg" >/dev/null; then
      created=1
      break
    fi
    echo "hdiutil create 第 ${attempt} 次失败，稍后重试..." >&2
    sleep 3
  done
  if [[ "$created" -ne 1 ]]; then
    echo "DMG 生成失败" >&2
    exit 1
  fi

  echo ">>> [DMG 3/3] 校验 DMG..."
  hdiutil verify "$dmg" >/dev/null

  MOUNT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/lidpop-dmg.XXXXXX")"
  hdiutil attach "$dmg" -readonly -nobrowse -noautoopen -mountpoint "$MOUNT_DIR" -quiet

  if [[ ! -d "$MOUNT_DIR/LidPop.app" ]]; then
    echo "校验失败: DMG 里没有 LidPop.app" >&2
    exit 1
  fi
  if [[ "$(readlink "$MOUNT_DIR/Applications")" != "/Applications" ]]; then
    echo "校验失败: DMG 里的 Applications 没有指向 /Applications" >&2
    exit 1
  fi
  # 确认打包后签名还是完整的（这里只是 ad-hoc 签名，不代表能过 Gatekeeper）
  codesign --verify --deep --strict "$MOUNT_DIR/LidPop.app"

  hdiutil detach "$MOUNT_DIR" -quiet >/dev/null 2>&1 || hdiutil detach "$MOUNT_DIR" -force -quiet >/dev/null 2>&1 || true
  rmdir "$MOUNT_DIR" 2>/dev/null || true
  MOUNT_DIR=""
  rm -rf "$STAGING"

  echo ">>> DMG 打包完成: $dmg"
}

package_zip() {
  local arch_suffix="$1"
  local zip="$ROOT/target/LidPop-macos-${arch_suffix}.zip"
  echo ">>> [Zip] 生成压缩包..."
  rm -f "$zip"
  (
    cd "$ROOT/target"
    ditto -c -k --sequesterRsrc --keepParent LidPop.app "$(basename "$zip")"
  )
  echo ">>> Zip 打包完成: $zip"
}

write_sha256() {
  local file="$1"
  if [[ ! -f "$file" ]]; then
    return
  fi
  (
    cd "$(dirname "$file")"
    local base
    base="$(basename "$file")"
    shasum -a 256 "$base" > "${base}.sha256"
  )
  echo ">>> SHA256 已生成: ${file}.sha256"
}

# 主流程
if [[ "$BUILD_APP" -eq 1 ]]; then
  build_app
fi

if [[ "$BUILD_DMG" -eq 1 || "$BUILD_ZIP" -eq 1 || ( "$GEN_SHA256" -eq 1 && "$BUILD_CAPTURE" -eq 0 ) ]]; then
  if [[ ! -d "$APP" ]]; then
    echo "找不到 ${APP}，请先运行 ./scripts/build-macos.sh 构建 App" >&2
    exit 1
  fi
  ARCH_SUFFIX="$(detect_bin_arch_suffix "$APP/Contents/MacOS/LidPopApp")"
  DMG_PATH="$ROOT/target/LidPop-macos-${ARCH_SUFFIX}.dmg"
  ZIP_PATH="$ROOT/target/LidPop-macos-${ARCH_SUFFIX}.zip"

  if [[ "$BUILD_DMG" -eq 1 ]]; then
    package_dmg "$ARCH_SUFFIX"
  fi
  if [[ "$BUILD_ZIP" -eq 1 ]]; then
    package_zip "$ARCH_SUFFIX"
  fi
  if [[ "$GEN_SHA256" -eq 1 ]]; then
    if [[ "$BUILD_DMG" -eq 1 || ( "$SKIP_BUILD" -eq 1 && -f "$DMG_PATH" ) ]]; then
      write_sha256 "$DMG_PATH"
    fi
    if [[ "$BUILD_ZIP" -eq 1 || ( "$SKIP_BUILD" -eq 1 && -f "$ZIP_PATH" ) ]]; then
      write_sha256 "$ZIP_PATH"
    fi
  fi
fi

if [[ "$BUILD_CAPTURE" -eq 1 ]]; then
  build_capture_cli
  CAPTURE_SUFFIX="$(detect_bin_arch_suffix "$ROOT/target/lidpop-capture")"
  CAPTURE_PATH="$ROOT/target/lidpop-capture-macos-${CAPTURE_SUFFIX}"
  if [[ "$GEN_SHA256" -eq 1 ]]; then
    write_sha256 "$CAPTURE_PATH"
  fi
fi

if [[ "$BUILD_APP" -eq 1 && "$BUILD_DMG" -eq 0 && "$BUILD_ZIP" -eq 0 ]]; then
  echo ">>> 启动方式: open \"$APP\""
fi
