#!/usr/bin/env python3
"""Windows ARM64 原生制品清单校验。

确保发布构建矩阵包含 windows-arm-64、发布聚合校验该 zip、安装器按
ARCH 选择原生包且缺包时显式报错（含下载链接），禁止跨架构回退 x64。
"""
import argparse
import sys
from pathlib import Path

import yaml

EXPECTED = {
    "platform": "windows-arm-64",
    "triplet": "arm64-windows",
    "rust_target": "aarch64-pc-windows-msvc",
    "cmake_arch": "-A ARM64",
}


def check_workflow(root: Path) -> list[str]:
    errors: list[str] = []
    path = root / ".github/workflows/release-build.yml"
    if not path.is_file():
        return [f"missing {path}"]
    data = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
    jobs = data.get("jobs", {})
    found = False
    for job in jobs.values():
        if not isinstance(job, dict):
            continue
        matrix = ((job.get("strategy") or {}).get("matrix") or {}).get("include") or []
        for leg in matrix:
            if not isinstance(leg, dict):
                continue
            if leg.get("platform") != EXPECTED["platform"]:
                continue
            found = True
            for key, want in EXPECTED.items():
                if leg.get(key) != want:
                    errors.append(f"release-build {EXPECTED['platform']} {key}={leg.get(key)!r}, want {want!r}")
            if leg.get("marker") != "platform-arm-64":
                errors.append("release-build windows-arm-64 marker 必须为 platform-arm-64")
    if not found:
        errors.append("release-build.yml 缺少 windows-arm-64 构建矩阵腿")
    if len(jobs) > 5:
        errors.append(f"release-build.yml 作业数 {len(jobs)} 超过 5")
    return errors


def check_package(root: Path) -> list[str]:
    path = root / ".github/workflows/release-package.yml"
    if not path.is_file():
        return [f"missing {path}"]
    text = path.read_text(encoding="utf-8")
    if "windows-arm-64" not in text:
        return ["release-package.yml 未校验 windows-arm-64 zip"]
    return []


def check_installer(root: Path) -> list[str]:
    path = root / "scripts/install.ps1"
    if not path.is_file():
        return [f"missing {path}"]
    text = path.read_text(encoding="utf-8")
    errors: list[str] = []
    if "function Get-OsArch" not in text or "RuntimeInformation" not in text:
        errors.append("install.ps1 缺少 Get-OsArch/RuntimeInformation 真实 OS 架构探测")
    if "'ARM64' { 'windows-arm-64' }" not in text:
        errors.append("install.ps1 未把 ARM64 映射到 windows-arm-64")
    if "'windows-arm-64' { @('windows-arm64'" not in text:
        errors.append("install.ps1 缺少仅同架构的 ARM64 别名表")
    if "windows-x64" in text.split("'windows-arm-64' {", 1)[-1].split("}", 1)[0]:
        errors.append("install.ps1 ARM64 分支不得回退 windows-x64")
    if "禁止跨架构降级" not in text or "releases/tag/" not in text:
        errors.append("install.ps1 缺包未显式报错并给出下载链接")
    return errors


def run_checks(root: Path) -> list[str]:
    return check_workflow(root) + check_package(root) + check_installer(root)


def selftest() -> int:
    here = Path(__file__).resolve().parents[3]
    if run_checks(here):
        return 1
    import tempfile

    with tempfile.TemporaryDirectory() as tmp:
        base = Path(tmp)
        (base / ".github/workflows").mkdir(parents=True)
        (base / "scripts").mkdir()
        (base / ".github/workflows/release-build.yml").write_text(
            "jobs:\n  b:\n    strategy:\n      matrix:\n        include:\n"
            "          - platform: windows-arm-64\n            triplet: arm64-windows\n"
            "            rust_target: aarch64-pc-windows-msvc\n            cmake_arch: -A ARM64\n"
            "            marker: platform-arm-64\n",
            encoding="utf-8",
        )
        (base / ".github/workflows/release-package.yml").write_text("windows-arm-64\n", encoding="utf-8")
        (base / "scripts/install.ps1").write_text(
            "function Get-OsArch { RuntimeInformation }\n"
            "'ARM64' { 'windows-arm-64' }\n"
            "'windows-arm-64' { @('windows-arm64') }\n"
            "禁止跨架构降级 https://github.com/openairymax/agentrt/releases/tag/\n",
            encoding="utf-8",
        )
        if run_checks(base):
            return 1
        (base / "scripts/install.ps1").write_text(
            (base / "scripts/install.ps1").read_text(encoding="utf-8").replace("windows-arm64", "windows-x64"),
            encoding="utf-8",
        )
        if not run_checks(base):
            return 1
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("root", nargs="?", default=".")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    errors = run_checks(Path(args.root).resolve())
    for err in errors:
        print(f"::error::{err}")
    if args.selftest and selftest() != 0:
        print("::error::check-win-arm64 selftest failed")
        return 1
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
