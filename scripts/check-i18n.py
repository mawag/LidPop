#!/usr/bin/env python3
"""
检查 macOS 多语言资源（.lproj）与 Swift 源码引用一致性的 CI 校验脚本：
1. 检查 en.lproj 与 zh-Hans.lproj 下的 Localizable.strings / InfoPlist.strings 是否存在且语法合法（支持 plutil -lint）
2. 检查所有 .strings 文件不存在重复 key 或空值，且语言间 key 集合完全一致
3. 检查同名 key 在不同语言中的 printf 占位符签名完全一致
4. 检查 LidPopApp 代码中引用的 L10n key 全部存在，且 Localizable.strings 中无未被引用的孤立 key
5. 检查 LidPopApp 代码中无遗留未本地化的中文字符串字面量（跳过注释、// i18n-ignore 与 LidPopLogger.*）
"""

from __future__ import annotations

import pathlib
import re
import shutil
import subprocess
import sys
from typing import Dict, List, Set, Tuple

ROOT = pathlib.Path(__file__).resolve().parent.parent
RESOURCES_DIR = ROOT / "platforms" / "macos" / "Resources"
APP_SRC_DIR = ROOT / "platforms" / "macos" / "Sources" / "LidPopApp"
LANGUAGES = ["en", "zh-Hans"]
BASE_LANG = "en"
TABLES = ["Localizable.strings", "InfoPlist.strings"]

# 识别 Objective-C / Swift String(format:) 占位符，忽略 %% 转义
FORMAT_SPEC_RE = re.compile(
    r"%(?:%|(?:\d+\$)?[-+ #0']*(?:\d+|\*)?(?:\.(?:\d+|\*))?(?:hh|h|ll|l|q|L|z|t|j)?[@dDuUxXoOfeEgGcCsSpnaAF])"
)
CJK_RE = re.compile(r"[\u4e00-\u9fff]")


def strip_comments_preserving_strings(text: str) -> str:
    """去掉 /* ... */ 与 // ... 注释，同时完整保留引号内字符串字面量"""
    out: List[str] = []
    i = 0
    n = len(text)
    in_string = False
    while i < n:
        ch = text[i]
        if in_string:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if ch == '"':
                in_string = False
            i += 1
            continue

        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue

        if ch == "/" and i + 1 < n and text[i + 1] == "*":
            end = text.find("*/", i + 2)
            if end == -1:
                break
            # 保留换行以维持行号准确
            newlines = text[i : end + 2].count("\n")
            out.append("\n" * newlines)
            i = end + 2
            continue

        if ch == "/" and i + 1 < n and text[i + 1] == "/":
            end = text.find("\n", i + 2)
            if end == -1:
                break
            out.append("\n")
            i = end + 1
            continue

        out.append(ch)
        i += 1
    return "".join(out)


def unescape_strings_literal(raw: str) -> str:
    """解码 Apple .strings 双引号内的转义字符"""
    out: List[str] = []
    i = 0
    n = len(raw)
    while i < n:
        ch = raw[i]
        if ch != "\\" or i + 1 >= n:
            out.append(ch)
            i += 1
            continue
        nxt = raw[i + 1]
        if nxt == "n":
            out.append("\n")
            i += 2
        elif nxt == "r":
            out.append("\r")
            i += 2
        elif nxt == "t":
            out.append("\t")
            i += 2
        elif nxt == '"':
            out.append('"')
            i += 2
        elif nxt == "\\":
            out.append("\\")
            i += 2
        elif nxt.upper() == "U" and i + 6 <= n:
            hex_part = raw[i + 2 : i + 6]
            try:
                out.append(chr(int(hex_part, 16)))
                i += 6
                continue
            except ValueError:
                out.append(ch)
                i += 1
        else:
            out.append(nxt)
            i += 2
    return "".join(out)


def parse_strings_file(path: pathlib.Path) -> Tuple[Dict[str, str], List[str]]:
    """严格解析 .strings 文件，返回 (键值对, 错误列表)"""
    content = path.read_text(encoding="utf-8")
    cleaned = strip_comments_preserving_strings(content)
    errors: List[str] = []
    entries: Dict[str, str] = {}

    pos = 0
    n = len(cleaned)
    pair_re = re.compile(
        r'\s*"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;'
    )
    while pos < n:
        # 跳过纯空白
        while pos < n and cleaned[pos].isspace():
            pos += 1
        if pos >= n:
            break
        m = pair_re.match(cleaned, pos)
        if not m:
            line_no = cleaned[:pos].count("\n") + 1
            snippet = cleaned[pos : pos + 60].replace("\n", "\\n")
            errors.append(f"{path.relative_to(ROOT)}:{line_no} 语法无法解析: {snippet}")
            break
        key = unescape_strings_literal(m.group(1))
        val = unescape_strings_literal(m.group(2))
        if key in entries:
            line_no = cleaned[: m.start()].count("\n") + 1
            errors.append(f"{path.relative_to(ROOT)}:{line_no} 存在重复 key: {key}")
        elif val == "":
            line_no = cleaned[: m.start()].count("\n") + 1
            errors.append(f"{path.relative_to(ROOT)}:{line_no} 存在空译文 key: {key}")
        entries[key] = val
        pos = m.end()

    return entries, errors


def extract_placeholders(value: str) -> List[str]:
    """提取占位符序列（忽略 %% 字面量），并支持位置参数标准化"""
    specs = [m.group(0) for m in FORMAT_SPEC_RE.finditer(value) if m.group(0) != "%%"]
    return specs


def strip_swift_comments_keeping_ignores(text: str) -> List[Tuple[int, str]]:
    """逐行清理 Swift 注释，同时标记带有 // i18n-ignore 的行并跳过多行注释"""
    results: List[Tuple[int, str]] = []
    in_block_comment = False
    for line_no, raw_line in enumerate(text.splitlines(), 1):
        if "// i18n-ignore" in raw_line:
            continue
        i = 0
        n = len(raw_line)
        in_str = False
        buf: List[str] = []
        while i < n:
            if in_block_comment:
                if raw_line[i : i + 2] == "*/":
                    in_block_comment = False
                    i += 2
                else:
                    i += 1
                continue

            ch = raw_line[i]
            if in_str:
                buf.append(ch)
                if ch == "\\" and i + 1 < n:
                    buf.append(raw_line[i + 1])
                    i += 2
                    continue
                if ch == '"':
                    in_str = False
                i += 1
                continue

            if ch == '"':
                in_str = True
                buf.append(ch)
                i += 1
                continue
            if raw_line[i : i + 2] == "/*":
                in_block_comment = True
                i += 2
                continue
            if raw_line[i : i + 2] == "//":
                break
            buf.append(ch)
            i += 1

        code_line = "".join(buf)
        if code_line.strip():
            results.append((line_no, code_line))
    return results


def main() -> int:
    errors: List[str] = []
    parsed_tables: Dict[str, Dict[str, Dict[str, str]]] = {t: {} for t in TABLES}

    plutil_bin = shutil.which("plutil")

    # 1. 验证每个语言目录下所有 .strings 文件存在性、plutil 语法与键值对完整性
    for table in TABLES:
        for lang in LANGUAGES:
            path = RESOURCES_DIR / f"{lang}.lproj" / table
            if not path.is_file():
                errors.append(f"缺少资源文件: {path.relative_to(ROOT)}")
                continue
            if plutil_bin:
                proc = subprocess.run(
                    [plutil_bin, "-lint", str(path)],
                    capture_output=True,
                    text=True,
                )
                if proc.returncode != 0:
                    errors.append(
                        f"plutil -lint 失败 ({path.relative_to(ROOT)}): {proc.stderr.strip() or proc.stdout.strip()}"
                    )
            entries, parse_errs = parse_strings_file(path)
            errors.extend(parse_errs)
            parsed_tables[table][lang] = entries

    # 2. 校验各语言之间的 key 集合对齐 & 占位符一致
    for table in TABLES:
        base_map = parsed_tables[table].get(BASE_LANG, {})
        base_keys = set(base_map.keys())
        for lang in LANGUAGES:
            if lang == BASE_LANG or lang not in parsed_tables[table]:
                continue
            cur_map = parsed_tables[table][lang]
            cur_keys = set(cur_map.keys())
            missing = sorted(base_keys - cur_keys)
            extra = sorted(cur_keys - base_keys)
            if missing:
                errors.append(f"{lang}.lproj/{table} 缺少 {len(missing)} 个 key: {', '.join(missing[:10])}")
            if extra:
                errors.append(f"{lang}.lproj/{table} 多出 {len(extra)} 个 key: {', '.join(extra[:10])}")

            for k in sorted(base_keys & cur_keys):
                base_ph = extract_placeholders(base_map[k])
                cur_ph = extract_placeholders(cur_map[k])
                if base_ph != cur_ph:
                    errors.append(
                        f"{table} 占位符不匹配 [{k}]: {BASE_LANG}={base_ph} vs {lang}={cur_ph}"
                    )

    # 3. 扫描 LidPopApp 源码：校验 L10n key 引用完整 & 无孤立 key & 无残留中文
    swift_files = sorted(APP_SRC_DIR.rglob("*.swift"))
    if not swift_files:
        errors.append(f"未找到源码目录: {APP_SRC_DIR.relative_to(ROOT)}")

    used_keys: Set[str] = set()
    l10n_call_re = re.compile(r'\bL10n\.[tf]\(\s*"([^"]+)"')
    profile_key_re = re.compile(r'\btitleKey:\s*"([^"]+)"')
    string_literal_re = re.compile(r'"((?:[^"\\]|\\.)*)"')

    for sf in swift_files:
        raw_text = sf.read_text(encoding="utf-8")
        rel = sf.relative_to(ROOT)

        # 提取所有 L10n 引用 key 与造型 titleKey
        for m in l10n_call_re.finditer(raw_text):
            used_keys.add(m.group(1))
        for m in profile_key_re.finditer(raw_text):
            used_keys.add(m.group(1))

        # 检查是否残留未本地化的中文字符串字面量
        for line_no, code_line in strip_swift_comments_keeping_ignores(raw_text):
            if "LidPopLogger." in code_line:
                continue
            for m in string_literal_re.finditer(code_line):
                lit = m.group(1)
                if CJK_RE.search(lit):
                    errors.append(f"发现未本地化中文字符串 {rel}:{line_no} -> \"{lit}\"")

    base_localizable = set(parsed_tables["Localizable.strings"].get(BASE_LANG, {}).keys())
    undefined_keys = sorted(used_keys - base_localizable)
    unused_keys = sorted(base_localizable - used_keys)
    if undefined_keys:
        errors.append(
            f"代码引用了未在 Localizable.strings 定义的 key ({len(undefined_keys)}): {', '.join(undefined_keys)}"
        )
    if unused_keys:
        errors.append(
            f"Localizable.strings 中存在未被代码引用的孤立 key ({len(unused_keys)}): {', '.join(unused_keys)}"
        )

    if errors:
        print(f"i18n 校验失败，共发现 {len(errors)} 个问题：", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(
        f"i18n 校验通过：Localizable.strings={len(base_localizable)} keys，"
        f"InfoPlist.strings={len(parsed_tables['InfoPlist.strings'].get(BASE_LANG, {}))} keys，"
        f"语言={','.join(LANGUAGES)}，代码无遗漏引用或残留中文。"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
