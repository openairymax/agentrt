#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""门禁调用面核对：workflow 里出现的门禁脚本必须存在，且自证步骤不得缺席。

为什么需要这条：门禁的价值全在「它能否判红」这一条上，而判红能力只有反例注入
能证明。A-5 曾经只以正向形态在流水线里跑——把门禁改坏也照样绿；本轮补上 selftest
后才发现同类风险对每一个带自证能力的脚本都存在：脚本里写了 selftest，workflow
却只调正向路径，等于自证能力永久休眠。人工评审看不见这种缺席，因为它表现为
「少了一行」，而不是报错。

判据两条，皆 fail-closed：
  1. workflow 引用的 `scripts/*.sh` / `.github/scripts/*.sh` 必须存在；
  2. 脚本自身支持 `selftest` 子命令的，workflow 必须至少有一处 `<脚本> selftest`
     调用（允许跨行续行符）。

用法：check-gate-invocation.py [workflows-dir] [repo-root]
      check-gate-invocation.py --selftest
退出：0 通过；1 判红；2 用法/环境错误。
"""

import re
import sys
import tempfile
from pathlib import Path

REF = re.compile(r"(?:scripts|\.github/scripts)/[A-Za-z0-9_.-]+\.sh")


def read(p):
    return p.read_text(encoding="utf-8", errors="replace")


def refs(wf_dir):
    """workflow 文本里引用的脚本相对路径 → 引用它的文件名集合。"""
    out = {}
    for f in sorted(wf_dir.rglob("*.yml")) + sorted(wf_dir.rglob("*.yaml")):
        text = read(f)
        for m in REF.finditer(text):
            out.setdefault(m.group(0), set()).add(f.name)
    return out


def has_selftest(script):
    return "selftest" in read(script)


def invoked_with_selftest(wf_dir, rel):
    """脚本名后紧跟 selftest（允许任意空白/续行）。"""
    name = re.escape(rel.split("/")[-1])
    pat = re.compile(name + r"[\"']?\s+selftest")
    for f in sorted(wf_dir.rglob("*.yml")) + sorted(wf_dir.rglob("*.yaml")):
        if pat.search(read(f)):
            return True
    return False


def check(wf_dir, root):
    bad = 0
    seen = refs(wf_dir)
    if not seen:
        print("::error::未在 workflow 中找到任何门禁脚本引用", file=sys.stderr)
        return 1
    for rel, where in sorted(seen.items()):
        p = root / rel
        if not p.is_file():
            print(f"::error::{rel}: 被 {', '.join(sorted(where))} 引用但文件不存在", file=sys.stderr)
            bad = 1
            continue
        if has_selftest(p) and not invoked_with_selftest(wf_dir, rel):
            print(
                f"::error::{rel}: 脚本支持 selftest，但 workflow 只调正向路径"
                f"（{', '.join(sorted(where))}）——自证能力休眠即判据失效",
                file=sys.stderr,
            )
            bad = 1
    if bad == 0:
        print(f"门禁调用面通过：{len(seen)} 个被引用的脚本，自证调用齐备")
    return bad


def selftest():
    """两向自证：缺自证调用必须判红，齐备必须放行。"""
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        (root / "scripts").mkdir()
        (root / "wf").mkdir()
        gate = root / "scripts" / "gate_demo.sh"
        gate.write_text("#!/bin/sh\ncase \"$1\" in selftest) exit 0 ;; esac\n", encoding="utf-8")
        wf = root / "wf" / "ci.yml"
        wf.write_text("run: bash scripts/gate_demo.sh run\n", encoding="utf-8")
        red = check(root / "wf", root)
        wf.write_text("run: |\n  bash scripts/gate_demo.sh selftest\n  bash scripts/gate_demo.sh run\n",
                      encoding="utf-8")
        green = check(root / "wf", root)
        wf.write_text("run: bash scripts/gate_missing.sh run\n", encoding="utf-8")
        missing = check(root / "wf", root)
    ok = red == 1 and green == 0 and missing == 1
    print("门禁调用面自检：" + ("PASS（缺自证判红 / 齐备放行 / 缺文件判红）" if ok else "FAIL"))
    return 0 if ok else 1


def main(argv):
    if "--selftest" in argv:
        return selftest()
    wf_dir = Path(argv[1]) if len(argv) > 1 else Path(".github/workflows")
    root = Path(argv[2]) if len(argv) > 2 else Path(".")
    if not wf_dir.is_dir():
        print(f"check-gate-invocation: 目录不存在: {wf_dir}", file=sys.stderr)
        return 2
    return check(wf_dir, root)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
