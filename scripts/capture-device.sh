#!/usr/bin/env bash
# 本地源码便捷入口：自动编译并运行单文件采集 CLI（target/lidpop-capture）。
# 外部普通用户无需克隆仓库，直接从 GitHub Release 下载 lidpop-capture-macos-universal 即可运行。

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/scripts/lidpop-capture.swift"
BIN="$ROOT/target/lidpop-capture"

if [[ ! -x "$BIN" || "$SRC" -nt "$BIN" ]]; then
  "$ROOT/scripts/build-macos.sh" --capture >&2
fi

exec "$BIN" "$@"
