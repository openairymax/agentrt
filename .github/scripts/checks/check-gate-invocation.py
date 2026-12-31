#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""门禁调用面核对：workflow 里出现的门禁脚本必须存在，且自证步骤不得缺席。

为什么需要这条：门禁的价值全在「它能否判红」这一条上，而判红能力只有反例注入
能证明。A-5 曾经只以正向形态在流水线里跑——把门禁改坏也照样绿；本轮补上 selftest
后才发现同类风险对每一个带自证能力的脚本都存在：脚本里写了 selftest，workflow
却只调正向路径，等于自证能力永久休眠。人工评审看不见这种缺席，因为它表现为
「少了一行」，而不是报错。

判据四条，皆 fail-closed：
  1. workflow 引用的 `scripts/*.sh` / `.github/scripts/*.sh` 必须存在；
  2. 脚本自身支持 `selftest` 子命令的，workflow 必须至少有一处 `<脚本> selftest`
     调用（允许跨行续行符）；
  3. 树里每一个 `scripts/gate_*.sh` 都必须能从某个 workflow 到达——直接调用，
     或经 `verify_release_gates.sh` 这类编排器间接调用（调用边递归求闭包）。
     不在闭包内的门禁与没有门禁等价：它有判据却永不执行，腐烂时不产生任何
     信号，表现为「少了一个调用点」而不是报错。确需主机/模型/长时程才可判的
     门禁登记在 EXEMPT 并写明理由，理由随判据一起评审；
  4. 可到达且未豁免的门禁必须自带 `selftest` 分派。判据 2 只管「写了自证就得
     被调用」，管不住「压根没写自证」——后者把判红能力永久缺席，且与「写坏了」
     一样安静。两条合起来才是闭环：有自证能力 + 被调用。

用法：check-gate-invocation.py [workflows-dir] [repo-root]
      check-gate-invocation.py --selftest
退出：0 通过；1 判红；2 用法/环境错误。
"""

import re
import sys
import tempfile
from pathlib import Path

REF = re.compile(r"(?<!tools/)(?:scripts|\.github/scripts)/[A-Za-z0-9_./-]+\.sh")

# 主机态门禁豁免：这些判据需要真实模型、真实硬件或长时程场景，CI runner
# 上没有可判对象。豁免不是「放行」，是把「为什么此处没有判据」写进判据文件，
# 使缺口可审计；任何新增豁免都要给出同等强度的理由。
EXEMPT = {
    "scripts/gate_runtime.sh": "T-1~T-9 需真实模型拉取/断网/并发/OOM 场景与长时程，由 285H 实机验收承担",
}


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


# 自证能力按「分派点」识别，不按字面出现：脚本里提到 selftest（例如仅调用
# 另一条门禁的 selftest、或注释里说明）不等于它自己可被自证。真分派只有两种
# 写法——case 分支 `selftest)`，或参数比较 `[ "${1:-}" = "selftest" ]`。
# 参数比较的子命令名允许带 `-`/`--` 前缀：`--selftest` 与 `selftest` 是同一
# 判据的两种拼法，漏认后者会让这类脚本的自证调用要求整体失效——它照样跑，
# 但「写了自证却没接线」从此不再判红，正是本判据要防的那类静默退役。
SELFTEST_DISPATCH = re.compile(
    r"""(selftest\)|["']?\$\{?1:?-[^}]*\}?["']?\s*=\s*["']?-*selftest)"""
)


def has_selftest(script):
    return SELFTEST_DISPATCH.search(read(script)) is not None


def invoked_with_selftest(wf_dir, rel):
    """脚本名后紧跟 selftest 或 --selftest（允许任意空白/续行）。"""
    name = re.escape(rel.split("/")[-1])
    pat = re.compile(name + r"[\"']?\s+-{0,2}selftest")
    for f in sorted(wf_dir.rglob("*.yml")) + sorted(wf_dir.rglob("*.yaml")):
        if pat.search(read(f)):
            return True
    return False


def reachable(root, roots):
    """从 workflow 直接调用的脚本出发，沿脚本间的调用引用求闭包。"""
    seen = set()
    todo = list(roots)
    while todo:
        rel = todo.pop()
        if rel in seen:
            continue
        seen.add(rel)
        p = root / rel
        if not p.is_file():
            continue
        for m in REF.finditer(read(p)):
            todo.append(m.group(0))
    return seen


def orphan_gates(root, reach):
    """仓内门禁脚本中既不可达、也未登记豁免的那些。"""
    found = []
    for f in sorted((root / "scripts").glob("gate_*.sh")):
        rel = f"scripts/{f.name}"
        if rel not in reach and rel not in EXEMPT:
            found.append(rel)
    return found


def proofless_gates(root, reach):
    """可达且未豁免、却没有 selftest 分派的门禁（判红能力永久缺席）。"""
    found = []
    for f in sorted((root / "scripts").glob("gate_*.sh")):
        rel = f"scripts/{f.name}"
        if rel in EXEMPT or rel not in reach:
            continue
        if not has_selftest(f):
            found.append(rel)
    return found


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
    reach = reachable(root, seen)
    orphans = orphan_gates(root, reach)
    for rel in orphans:
        print(
            f"::error::{rel}: 门禁不可从任何 workflow 到达（直接调用与编排器"
            f"间接调用皆无）——有判据却永不执行，腐烂时无信号；要么接入流水线，"
            f"要么在 EXEMPT 里登记主机态理由",
            file=sys.stderr,
        )
        bad = 1
    for rel in proofless_gates(root, reach):
        print(
            f"::error::{rel}: 可达门禁没有 selftest 分派——判红能力永久缺席，"
            f"把判据改坏也不会产生信号；补反例注入，或连同理由一起登记 EXEMPT",
            file=sys.stderr,
        )
        bad = 1
    if bad == 0:
        exempted = ", ".join(sorted(EXEMPT)) or "无"
        print(
            f"门禁调用面通过：{len(seen)} 个直接引用、{len(reach)} 个可达脚本，"
            f"自证调用齐备；豁免（主机态）: {exempted}"
        )
    return bad


def selftest():
    """六向自证：缺自证调用、孤儿门禁、无自证能力、缺文件各自判红，其余放行。"""
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        (root / "scripts").mkdir()
        (root / "wf").mkdir()
        gate = root / "scripts" / "gate_demo.sh"
        gate.write_text("#!/bin/sh\ncase \"$1\" in selftest) exit 0 ;; esac\n", encoding="utf-8")
        # 孤儿门禁：文件在、自证在，但没有任何 workflow 调用点
        orphan = root / "scripts" / "gate_orphan.sh"
        orphan.write_text("#!/bin/sh\ncase \"$1\" in selftest) exit 0 ;; esac\n", encoding="utf-8")
        wf = root / "wf" / "ci.yml"
        wf.write_text("run: bash scripts/gate_demo.sh run\n", encoding="utf-8")
        red = check(root / "wf", root)
        wf.write_text("run: |\n  bash scripts/gate_demo.sh selftest\n  bash scripts/gate_demo.sh run\n",
                      encoding="utf-8")
        orphan_red = check(root / "wf", root)
        wf.write_text(
            "run: |\n  bash scripts/gate_demo.sh selftest\n  bash scripts/gate_orphan.sh selftest\n",
            encoding="utf-8",
        )
        green = check(root / "wf", root)
        wf.write_text("run: bash scripts/gate_demo.sh selftest\n", encoding="utf-8")
        EXEMPT["scripts/gate_orphan.sh"] = "selftest 注入的豁免"
        try:
            exempt_ok = check(root / "wf", root)
        finally:
            del EXEMPT["scripts/gate_orphan.sh"]
        # 判据四的反例：门禁可达、被调用，但压根没有 selftest 分派
        noproof = root / "scripts" / "gate_noproof.sh"
        noproof.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        wf.write_text(
            "run: |\n  bash scripts/gate_demo.sh selftest\n  bash scripts/gate_orphan.sh selftest\n"
            "  bash scripts/gate_noproof.sh run\n",
            encoding="utf-8",
        )
        noproof_red = check(root / "wf", root)
        noproof.unlink()
        # 判据二的反例：门禁用 `--selftest` 拼法自证，workflow 只调正向路径。
        # 两种拼法必须同等对待，否则「漏认分派点」会让接线要求整体失效。
        dash = root / "scripts" / "gate_dash.sh"
        dash.write_text(
            '#!/bin/sh\n[ "${1:-}" = "--selftest" ] && exit 0\nexit 0\n', encoding="utf-8")
        wf.write_text(
            "run: |\n  bash scripts/gate_demo.sh selftest\n  bash scripts/gate_orphan.sh selftest\n"
            "  bash scripts/gate_dash.sh run\n",
            encoding="utf-8",
        )
        dash_red = check(root / "wf", root)
        wf.write_text(
            "run: |\n  bash scripts/gate_demo.sh selftest\n  bash scripts/gate_orphan.sh selftest\n"
            "  bash scripts/gate_dash.sh --selftest\n",
            encoding="utf-8",
        )
        dash_ok = check(root / "wf", root)
        dash.unlink()
        wf.write_text("run: bash scripts/gate_missing.sh run\n", encoding="utf-8")
        missing = check(root / "wf", root)
    ok = (red == 1 and orphan_red == 1 and green == 0 and exempt_ok == 0
          and noproof_red == 1 and dash_red == 1 and dash_ok == 0 and missing == 1)
    print("门禁调用面自检：" + (
        "PASS（缺自证判红 / 孤儿判红 / 无自证能力判红 / 齐备放行 / 豁免放行 /"
        " --selftest 拼法判红与放行 / 缺文件判红）"
        if ok else "FAIL"))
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
