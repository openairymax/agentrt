#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""shell/PS 变量紧邻多字节字符的闸门。

为什么要这条闸门：`$home` 后面直接跟中文标点（如 `（`）时，
  - macOS 自带 bash 3.2 在非 UTF-8 locale 下会把紧随其后的高位字节
    当成变量名的一部分，`set -u` 下报 `home\xef\xbc: unbound variable`，
    不开 `set -u` 则静默输出错行；
  - PowerShell 的变量名允许 CJK，`$DefaultHome（` 会被解析成另一个变量，
    结果是空串。
两者都是「在开发机 Linux 上永远看不到」的跨平台缺陷，实测已在 macOS 腿
上把 A-4 隔离门禁的一次真实判定变成 shell 报错。写法上只有一个要求：
变量后紧跟非 ASCII 字节时用 `${var}` 显式定界。

用法: check-sh-var-brace.py [--selftest] [文件...]
退出: 0 通过 / 1 命中 / 2 用法或读取错误
"""

import pathlib
import re
import sys

NAME = re.compile(rb"\$([A-Za-z_][A-Za-z0-9_]*)")
GLOBS = ("scripts/**/*.sh", "scripts/**/*.ps1", ".github/scripts/**/*.sh")

BAD = b'echo "\xe8\x85\xbf$home\xef\xbc\x89"\n'
GOOD = b'echo "\xe8\x85\xbf${home}\xef\xbc\x89"\n'
QUOTED = b"echo '$home\xef\xbc\x89'\n"


def scan(data):
    """按字节扫描，跳过单引号串与注释；返回命中行号与变量名。"""
    hits, i, n = [], 0, len(data)
    in_s = in_d = False
    while i < n:
        ch = data[i : i + 1]
        if ch == b"#" and not in_s and not in_d:
            j = data.find(b"\n", i)
            i = n if j < 0 else j
            continue
        if ch == b"\\" and not in_s:
            i += 2
            continue
        if ch == b"'" and not in_d:
            in_s = not in_s
            i += 1
            continue
        if ch == b'"' and not in_s:
            in_d = not in_d
            i += 1
            continue
        if ch == b"$" and not in_s:
            m = NAME.match(data, i)
            if m:
                nxt = data[m.end() : m.end() + 1]
                if nxt and nxt[0] >= 0x80:
                    line = data[:i].count(b"\n") + 1
                    hits.append((line, m.group(1).decode("ascii", "replace")))
                i = m.end()
                continue
        i += 1
    return hits


def selftest():
    bad = scan(BAD)
    assert len(bad) == 1 and bad[0][1] == "home", f"反例未检出: {bad}"
    assert scan(GOOD) == [], "正例被误判"
    assert scan(QUOTED) == [], "单引号串不该判红"
    print("闸门自检通过：反例检出 / 正例与单引号串不误判")
    return 0


def main(argv):
    if "--selftest" in argv:
        return selftest()
    files = [p for p in argv[1:] if not p.startswith("-")]
    if not files:
        root = pathlib.Path(".")
        files = [str(p) for g in GLOBS for p in sorted(root.glob(g))]
    total = 0
    for f in files:
        try:
            data = pathlib.Path(f).read_bytes()
        except OSError as exc:
            print(f"::error::无法读取 {f}: {exc}", file=sys.stderr)
            return 2
        for line, name in scan(data):
            print(
                f"::error file={f},line={line}::{f}:{line} 变量 ${name} 紧跟多字节字符，"
                f"须写成 ${{{name}}}（macOS bash 3.2 / PowerShell 会把后续字节并进变量名）",
                file=sys.stderr,
            )
            total += 1
    if total:
        print(f"变量定界闸门判红：{total} 处", file=sys.stderr)
        return 1
    print(f"变量定界闸门通过：{len(files)} 文件")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
