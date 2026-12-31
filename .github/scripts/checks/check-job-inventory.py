#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""作业清单闸门：门禁「还在跑」必须每次推送都可核对。

运行时绿不等于覆盖没缩水。删除、改名、搬移一个作业后，YAML 仍合法、
actionlint 仍通过、推送仍绿——消失的门禁不留痕迹。本闸门把
`.github/required-jobs.yml` 与磁盘上的实际作业集合逐项比对：
  1. 清单登记的工作流文件必须存在；
  2. 清单登记的作业必须在文件内存在（缺 = 门禁被删或改名）；
  3. 文件内的作业必须在清单登记（多 = 新门禁未登记，判据无人复核）；
  4. 磁盘上的工作流文件必须登记（新工作流绕不过清单）。
只比集合，不比顺序：执行顺序由 needs 图表达，属于拓扑闸门的事。
同时核对工作流与复合 action 引用的外部 action：必须钉到 40 位 commit
SHA 并带版本注释，防止 tag 被移动后构建内容漂移。

用法: check-job-inventory.py [inventory] [workflows-dir]
退出: 0 通过 / 1 漂移 / 2 读取或解析错误
"""

import pathlib
import re
import sys

import yaml


def fail(msg):
    print(f"::error::{msg}", file=sys.stderr)


def load_yaml(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return yaml.safe_load(fh)
    except (OSError, yaml.YAMLError) as exc:
        fail(f"无法解析 {path}: {exc}")
        sys.exit(2)


def jobs_of(path):
    doc = load_yaml(path)
    jobs = doc.get("jobs") if isinstance(doc, dict) else None
    if not isinstance(jobs, dict):
        fail(f"{path.name} 缺少 jobs")
        sys.exit(2)
    return set(jobs)


USES_RE = re.compile(r"^(\s*(?:-\s+)?uses:\s+)(\S+)(.*)$")
SHA_RE = re.compile(r"^[0-9a-f]{40}$")


def check_action_pins(files):
    problems = []
    for path in files:
        for lineno, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            match = USES_RE.match(raw)
            if not match:
                continue
            ref, tail = match.group(2), match.group(3)
            if ref.startswith("./") or ref.startswith("docker://"):
                continue
            if "@" not in ref:
                problems.append(f"{path.name}:{lineno} action 缺少 @ref: {ref}")
                continue
            _, rev = ref.rsplit("@", 1)
            if not SHA_RE.match(rev):
                problems.append(
                    f"{path.name}:{lineno} action 未钉 40 位 SHA: {ref}")
            if not re.search(r"#\s*\S+", tail):
                problems.append(
                    f"{path.name}:{lineno} action 缺少版本注释: {ref}")
    return problems


def main(argv):
    inv_path = pathlib.Path(argv[1] if len(argv) > 1 else ".github/required-jobs.yml")
    root = pathlib.Path(argv[2] if len(argv) > 2 else ".github/workflows")
    if not root.is_dir():
        fail(f"目录不存在: {root}")
        return 2
    doc = load_yaml(inv_path)
    declared = doc.get("workflows") if isinstance(doc, dict) else None
    if not isinstance(declared, dict):
        fail(f"{inv_path} 缺少 workflows 映射")
        return 2

    on_disk = {p.name for p in sorted(root.glob("*.yml")) + sorted(root.glob("*.yaml"))}
    problems = []
    for name in sorted(set(declared) - on_disk):
        problems.append(f"清单登记了不存在的工作流 {name}")
    for name in sorted(on_disk - set(declared)):
        problems.append(f"工作流 {name} 未登记（新增文件须在 {inv_path.name} 登记）")

    for name in sorted(set(declared) & on_disk):
        required = declared[name] or []
        if not isinstance(required, list) or not all(isinstance(j, str) for j in required):
            problems.append(f"{name}: 清单项必须是作业名列表")
            continue
        actual = jobs_of(root / name)
        for job in sorted(set(required) - actual):
            problems.append(f"{name}: 清单要求的作业 {job} 不在文件内（被删或改名？）")
        for job in sorted(actual - set(required)):
            problems.append(f"{name}: 作业 {job} 未登记（新门禁须登记并说明判据）")

    pin_files = sorted(root.glob("*.yml")) + sorted(root.glob("*.yaml"))
    actions_dir = root.parent / "actions"
    if actions_dir.is_dir():
        pin_files += sorted(actions_dir.glob("*/action.yml"))
    problems.extend(check_action_pins(pin_files))

    if problems:
        for item in problems:
            fail(item)
        print(
            f"作业清单漂移 {len(problems)} 处；有意变更请同提交更新 {inv_path}",
            file=sys.stderr,
        )
        return 1
    total = sum(len(v or []) for v in declared.values())
    print(f"作业清单通过：{len(declared)} 工作流 / {total} 作业")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
