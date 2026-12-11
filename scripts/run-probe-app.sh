#!/usr/bin/env bash
# 把 probe-macos-bt.swift 打成带 Info.plist 的 ProbeBT.app 再运行。
# 为什么要这样：裸命令行进程拿不到蓝牙守护进程的回调（通道打开会一直卡住），
# 以 .app bundle 身份启动后，系统才会按 bundle 弹蓝牙授权、并正常回调。

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/scripts/probe-macos-bt.swift"
APP="$ROOT/target/ProbeBT.app"
BIN="$APP/Contents/MacOS/ProbeBT"
LOG_FILE=""

cleanup() {
  if [[ -n "$LOG_FILE" && -f "$LOG_FILE" ]]; then
    rm -f "$LOG_FILE"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
用法：
  ./scripts/run-probe-app.sh [--rebuild] [--direct] <子命令> [参数...]

子命令（和 probe-macos-bt.swift 一致）：
  list [--sdp-refresh <名称或MAC>] [--device <名称或MAC>] [--json]
                                         已配对设备与 SDP 服务
  ioreg                                  IORegistry 与 system_profiler 里的电量信息
  probe-apple <名称或MAC> [--mode off|anc|transparency|adaptive]
                                         探测 Apple/Beats 原生属性与 CoreAudio 'lstm' 端点
  test-l2cap <名称或MAC> [--psm 0x1001] [--anc off|anc|transparency|adaptive]
                                         打开 L2CAP 通道并发送测试握手
  test-rfcomm <名称或MAC> [--channel N]  只打开 RFCOMM 通道并监听 5 秒，不发任何字节

前置标志：
  --rebuild   强制重新编译并签名（单独使用只构建、不运行）
  --direct    不用 open 启动，直接执行 .app 里的二进制（对照实验用）

示例：
  ./scripts/run-probe-app.sh list
  ./scripts/run-probe-app.sh list --sdp-refresh "Redmi" --device "Redmi"
  ./scripts/run-probe-app.sh ioreg
  ./scripts/run-probe-app.sh probe-apple "Beats"
  ./scripts/run-probe-app.sh test-rfcomm Redmi --channel 24

注意：test-l2cap 会向耳机发送握手字节，只对自己的设备运行。
首次运行如果弹出蓝牙授权，请点「允许」；没弹的话去
「系统设置 → 隐私与安全性 → 蓝牙」里给 ProbeBT 打勾。
EOF
}

REBUILD=0
DIRECT=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rebuild) REBUILD=1; shift ;;
    --direct) DIRECT=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) break ;;
  esac
done

# 没给子命令：既没要求重编就打印帮助；只要求重编则只构建不运行
if [[ $# -eq 0 && $REBUILD -eq 0 ]]; then
  usage
  exit 0
fi

# 需要编译的情况：产物不存在、源码比产物新、或显式要求重编
# 构建提示全部输出到 stderr，避免污染 --json 等子命令的标准输出
if [[ $REBUILD -eq 1 || ! -x "$BIN" || "$SRC" -nt "$BIN" ]]; then
  echo ">>> 编译并打包 ProbeBT.app ..." >&2
  mkdir -p "$APP/Contents/MacOS" "$ROOT/target/swift-module-cache"
  swiftc -O \
    -module-cache-path "$ROOT/target/swift-module-cache" \
    -framework Foundation -framework IOBluetooth -framework AppKit \
    "$SRC" -o "$BIN"

  cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>io.github.mawag.lidpop.probe-bt</string>
  <key>CFBundleName</key><string>ProbeBT</string>
  <key>CFBundleExecutable</key><string>ProbeBT</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSUIElement</key><true/>
  <key>NSBluetoothAlwaysUsageDescription</key>
  <string>LidPop 需要蓝牙权限，用于读取已配对设备信息并探测控制通道。</string>
</dict>
</plist>
PLIST

  # ad-hoc 签名，让系统蓝牙权限记录对得上这个 bundle
  codesign --force --deep --sign - "$APP"
  echo ">>> 打包完成：$APP" >&2
fi

if [[ $# -eq 0 ]]; then
  exit 0
fi

if [[ $DIRECT -eq 1 ]]; then
  # 对照实验：直接跑二进制，输出就是终端输出
  exec "$BIN" "$@"
fi

# 默认走 open：以真正的 .app 身份启动，输出靠 --out 日志文件带回终端
LOG_FILE="$(mktemp "${TMPDIR:-/tmp}/lidpop-probe.XXXXXX.log")"
open -W -n "$APP" --args --out "$LOG_FILE" "$@"

if [[ -s "$LOG_FILE" ]]; then
  cat "$LOG_FILE"
else
  echo "!!! 没有拿到任何输出。很可能是蓝牙权限没放行：" >&2
  echo "!!! 请看看有没有蓝牙授权弹窗没点，或去「系统设置 → 隐私与安全性 → 蓝牙」给 ProbeBT 打勾，然后重跑。" >&2
  exit 1
fi
