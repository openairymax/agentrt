#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""CI 控制面结构治理闸门。

固定 .github 的可审计结构：脚本不得散落在 scripts 根目录，必须归入
职责分层目录；actions 必须一目录一 action.yml 且全部被工作流引用；
工作流/action/脚本引用的 .github/scripts 路径必须真实存在；.github 下
除根 README.md 外不得出现 Markdown 文档。
"""
from __future__ import annotations

import argparse
import re
import shutil
import sys
import tempfile
from pathlib import Path

ALLOWED_DIRS = (
    "bootstrap", "checks", "dataset", "git", "pipeline",
    "quality", "release", "reports", "verify",
)
SCRIPT_REF = re.compile(
    r"\.github/scripts/[A-Za-z0-9_./-]+\.(?:sh|py|ps1)"
)
ACTION_USE = re.compile(
    r"(?:\./)?\.github/actions/([A-Za-z0-9_-]+)"
)
CORE_ACTION_KEYS = ("name:", "description:", "runs:")


def _iter_text(path: Path):
    try:
        return path.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return ""


def validate(repo_root: Path) -> list[str]:
    """返回结构违规列表；空列表即通过。"""
    errs: list[str] = []
    gh = repo_root / ".github"
    scripts = gh / "scripts"
    if not scripts.is_dir():
        return [".github/scripts 缺失"]

    if scripts.is_dir():
        for entry in sorted(scripts.iterdir()):
            if entry.name == "__pycache__" or entry.name == ".gitkeep":
                continue
            if entry.is_file():
                errs.append(f"脚本散落在 scripts 根目录: {entry.name}")
            elif entry.is_dir() and entry.name not in ALLOWED_DIRS:
                errs.append(f"未登记的 scripts 分类目录: {entry.name}")
        for name in ALLOWED_DIRS:
            if not (scripts / name).is_dir():
                errs.append(f"缺少 scripts 分类目录: {name}")

    for p in sorted(gh.rglob("*.md")):
        if p.relative_to(repo_root) != Path(".github/README.md"):
            errs.append(f".github 内非 README Markdown: {p.relative_to(repo_root)}")

    actions = gh / "actions"
    action_names: set[str] = set()
    if actions.is_dir():
        for entry in sorted(actions.iterdir()):
            if entry.is_file():
                errs.append(f"actions 根目录存在散落文件: {entry.name}")
                continue
            if entry.name == "__pycache__":
                continue
            action_names.add(entry.name)
            manifest = entry / "action.yml"
            if not manifest.is_file():
                errs.append(f"action 缺少 action.yml: {entry.name}")
                continue
            body = _iter_text(manifest)
            for key in CORE_ACTION_KEYS:
                if key not in body:
                    errs.append(f"action.yml 缺少 {key} 字段: {entry.name}")

    referenced: set[str] = set()
    scan_paths: list[Path] = []
    wf = gh / "workflows"
    if wf.is_dir():
        scan_paths.extend(sorted(wf.glob("*.yml")))
        scan_paths.extend(sorted(wf.glob("*.yaml")))
    if actions.is_dir():
        scan_paths.extend(sorted(actions.glob("*/action.yml")))
    if scripts.is_dir():
        scan_paths.extend(
            p for p in sorted(scripts.rglob("*"))
            if p.is_file() and p.suffix in (".sh", ".py", ".ps1", ".yml", ".yaml")
        )
    root_scripts = repo_root / "scripts"
    if root_scripts.is_dir():
        scan_paths.extend(
            p for p in sorted(root_scripts.rglob("*"))
            if p.is_file() and p.suffix in (".sh", ".py", ".ps1")
        )

    for path in scan_paths:
        if path.name == "check-ci-layout.py":
            continue
        body = _iter_text(path)
        rel = path.relative_to(repo_root)
        for ref in sorted(set(SCRIPT_REF.findall(body))):
            if not (repo_root / ref).is_file():
                errs.append(f"{rel}: 引用不存在的脚本 {ref}")
        for name in sorted(set(ACTION_USE.findall(body))):
            if not (actions / name / "action.yml").is_file():
                errs.append(f"{rel}: 引用不存在的 action {name}")
            referenced.add(name)

    for name in sorted(action_names - referenced):
        errs.append(f"action 未被任何工作流引用: {name}")
    return errs


def selftest() -> int:
    tmp = Path(tempfile.mkdtemp(prefix="ci-layout-"))
    try:
        gh = tmp / ".github"
        scripts = gh / "scripts"
        for name in ALLOWED_DIRS:
            (scripts / name).mkdir(parents=True, exist_ok=True)
        (gh / "workflows").mkdir(parents=True, exist_ok=True)
        (gh / "README.md").write_text("# ci\n", encoding="utf-8")
        (scripts / "checks" / "ok.sh").write_text("#!/bin/sh\n", encoding="utf-8")
        action = gh / "actions" / "demo"
        action.mkdir(parents=True, exist_ok=True)
        (action / "action.yml").write_text(
            "name: demo\ndescription: d\nruns:\n  using: composite\n", encoding="utf-8")
        wf = gh / "workflows" / "demo.yml"
        good_wf = (
            "jobs:\n  t:\n    steps:\n"
            "      - uses: ./.github/actions/demo\n"
            "      - run: bash .github/scripts/checks/ok.sh\n"
        )
        wf.write_text(good_wf, encoding="utf-8")
        if validate(tmp):
            print("selftest FAIL 合规结构被拒", validate(tmp), file=sys.stderr)
            return 1
        (scripts / "loose.sh").write_text("#!/bin/sh\n", encoding="utf-8")
        if not any("散落" in e for e in validate(tmp)):
            print("selftest FAIL 未检出根目录散落脚本", file=sys.stderr)
            return 1
        (scripts / "loose.sh").unlink()
        (scripts / "legacy").mkdir()
        if not any("分类目录" in e for e in validate(tmp)):
            print("selftest FAIL 未检出未登记分类", file=sys.stderr)
            return 1
        shutil.rmtree(scripts / "legacy")
        (gh / "workflows" / "note.md").write_text("x\n", encoding="utf-8")
        if not any("Markdown" in e for e in validate(tmp)):
            print("selftest FAIL 未检出非 README Markdown", file=sys.stderr)
            return 1
        (gh / "workflows" / "note.md").unlink()
        wf.write_text(good_wf + "      - run: bash .github/scripts/checks/gone.sh\n",
                      encoding="utf-8")
        if not any("不存在" in e for e in validate(tmp)):
            print("selftest FAIL 未检出失效脚本引用", file=sys.stderr)
            return 1
        wf.write_text(good_wf, encoding="utf-8")
        orphan = gh / "actions" / "orphan"
        orphan.mkdir()
        (orphan / "action.yml").write_text(
            "name: orphan\ndescription: d\nruns:\n  using: composite\n", encoding="utf-8")
        if not any("未被任何工作流引用" in e for e in validate(tmp)):
            print("selftest FAIL 未检出孤立 action", file=sys.stderr)
            return 1
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print("check-ci-layout selftest OK")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--selftest", action="store_true")
    ap.add_argument("--repo-root", default=".")
    args = ap.parse_args()
    if args.selftest:
        return selftest()
    root = Path(args.repo_root).resolve()
    errs = validate(root)
    if errs:
        for e in errs:
            print(f"FAIL {e}", file=sys.stderr)
        return 1
    scripts = root / ".github/scripts"
    dirs = sum(1 for p in scripts.iterdir() if p.is_dir() and p.name != "__pycache__")
    actions = root / ".github/actions"
    acts = sum(1 for p in actions.iterdir() if p.is_dir()) if actions.is_dir() else 0
    print(f"CI 控制面结构闸门通过：{dirs} 个脚本分层目录 / {acts} 个 action")
    return 0


if __name__ == "__main__":
    sys.exit(main())
