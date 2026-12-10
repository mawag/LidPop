#!/usr/bin/env bash
# 把 platforms/macos/Resources/AppIcon.svg 生成 AppIcon.icns。
# 只用系统自带的 qlmanage / swiftc / sips / iconutil，不用额外装 librsvg。
# 改了 SVG 之后跑一次，把生成的 .icns 一起提交。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SVG="$ROOT/platforms/macos/Resources/AppIcon.svg"
ICNS="$ROOT/platforms/macos/Resources/AppIcon.icns"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo ">>> [1/4] 渲染 SVG（1024px）..."
qlmanage -t -s 1024 -o "$TMP" "$SVG" >/dev/null 2>&1
RAW="$TMP/AppIcon.svg.png"
[ -f "$RAW" ] || { echo "SVG 渲染失败：$SVG" >&2; exit 1; }

# SVG 是全出血方块。macOS 13~15 不会自动套圆角，所以这里按 Apple 的图标模板处理：
# 1024 画布里放 824 的圆角方块，四周留透明边，再加一层轻阴影。
echo ">>> [2/4] 套圆角与留边..."
cat > "$TMP/compose.swift" <<'SWIFT'
import AppKit

let canvas = 1024
let inner: CGFloat = 824
let margin = (CGFloat(canvas) - inner) / 2
let radius: CGFloat = 185.4

guard CommandLine.arguments.count == 3,
      let src = NSImage(contentsOfFile: CommandLine.arguments[1]),
      let cg = src.cgImage(forProposedRect: nil, context: nil, hints: nil),
      let ctx = CGContext(
        data: nil, width: canvas, height: canvas, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
else {
    FileHandle.standardError.write(Data("读取或创建画布失败\n".utf8))
    exit(1)
}

let rect = CGRect(x: margin, y: margin, width: inner, height: inner)
let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

// 先画带阴影的底，再把图标裁进圆角里
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 24, color: CGColor(gray: 0, alpha: 0.30))
ctx.setFillColor(CGColor(gray: 0, alpha: 1))
ctx.addPath(path)
ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(path)
ctx.clip()
ctx.draw(cg, in: rect)
ctx.restoreGState()

guard let out = ctx.makeImage(),
      let png = NSBitmapImageRep(cgImage: out).representation(using: .png, properties: [:])
else { exit(1) }
try png.write(to: URL(fileURLWithPath: CommandLine.arguments[2]))
SWIFT
swiftc -O "$TMP/compose.swift" -o "$TMP/compose"
"$TMP/compose" "$RAW" "$TMP/icon_1024.png"

echo ">>> [3/4] 缩出各尺寸..."
SET="$TMP/AppIcon.iconset"
mkdir "$SET"
for s in 16 32 128 256 512; do
  sips -z "$s" "$s" "$TMP/icon_1024.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
  sips -z "$((s * 2))" "$((s * 2))" "$TMP/icon_1024.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done

echo ">>> [4/4] 打包 .icns..."
iconutil -c icns "$SET" -o "$ICNS"
echo "完成：$ICNS"
