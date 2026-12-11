#!/usr/bin/env bash
# 把已构建好的 target/LidPop.app 打成拖拽安装用的 DMG：
#   1. 在 staging 目录里放 LidPop.app 和指向 /Applications 的链接
#   2. hdiutil 生成压缩 DMG（UDZO）
#   3. 校验镜像完整性，挂载确认内容齐全后卸载
#
# 只用 macOS 自带的 hdiutil，不签名、不公证，也不动 App 的隔离属性。
# 先跑 ./scripts/build-macos.sh 生成 App，再跑本脚本。

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/target/LidPop.app"
VOLNAME="LidPop"
STAGING="$ROOT/target/dmg-staging"
MOUNT_DIR=""

case "${1:-}" in
  "") ;;
  -h|--help)
    echo "用法: ./scripts/build-dmg.sh"
    echo "输入: target/LidPop.app（由 ./scripts/build-macos.sh 生成）"
    echo "输出: target/LidPop-macos-<架构>.dmg，通用二进制是 universal，单架构是 arm64 / x86_64"
    exit 0
    ;;
  *)
    echo "未知参数: $1" >&2
    exit 1
    ;;
esac

# 不管成功还是中途失败，都把挂载点和临时目录收拾掉
cleanup() {
  if [[ -n "$MOUNT_DIR" ]]; then
    hdiutil detach "$MOUNT_DIR" -quiet >/dev/null 2>&1 || hdiutil detach "$MOUNT_DIR" -force -quiet >/dev/null 2>&1 || true
    rmdir "$MOUNT_DIR" 2>/dev/null || true
  fi
  rm -rf "$STAGING"
}
trap cleanup EXIT

if [[ ! -d "$APP" ]]; then
  echo "找不到 ${APP}，请先运行 ./scripts/build-macos.sh" >&2
  exit 1
fi

# 文件名跟着 App 实际包含的架构走，免得本机单架构的包被当成通用版发出去
ARCHS="$(lipo -archs "$APP/Contents/MacOS/LidPopApp")"
if [[ " $ARCHS " == *" arm64 "* && " $ARCHS " == *" x86_64 "* ]]; then
  ARCH_SUFFIX="universal"
elif [[ "$ARCHS" == "arm64" || "$ARCHS" == "x86_64" ]]; then
  ARCH_SUFFIX="$ARCHS"
else
  echo "无法识别的架构组合: $ARCHS" >&2
  exit 1
fi
DMG="$ROOT/target/LidPop-macos-${ARCH_SUFFIX}.dmg"

echo ">>> [1/3] 准备 staging 目录..."
rm -rf "$STAGING"
mkdir -p "$STAGING"
# ditto 会保留扩展属性和签名，比 cp -R 稳妥
ditto "$APP" "$STAGING/LidPop.app"
# 必须是指向系统 /Applications 的链接，用户拖进去才落到正确位置
ln -s /Applications "$STAGING/Applications"

echo ">>> [2/3] 生成 DMG..."
rm -f "$DMG"
# GitHub 的 macOS runner 上 hdiutil create 偶尔报 Resource busy，失败了重试几次
created=0
for attempt in 1 2 3; do
  if hdiutil create \
      -volname "$VOLNAME" \
      -srcfolder "$STAGING" \
      -fs HFS+ \
      -format UDZO \
      -ov \
      "$DMG" >/dev/null; then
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

echo ">>> [3/3] 校验 DMG..."
hdiutil verify "$DMG" >/dev/null

MOUNT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/lidpop-dmg.XXXXXX")"
hdiutil attach "$DMG" -readonly -nobrowse -noautoopen -mountpoint "$MOUNT_DIR" -quiet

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

echo ">>> 打包完成: $DMG"
