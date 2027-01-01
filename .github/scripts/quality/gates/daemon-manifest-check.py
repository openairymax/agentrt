#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
# 守护清单一致性检查：CMake add_subdirectory(<name>_d) 与 01-daemon.md 表互相校验。

import os
import re
import sys
from pathlib import Path

CMAKE_RE = re.compile(r"^\s*add_subdirectory\(\s*([a-z0-9_]+_d)\s*\)")
ROW_RE = re.compile(r"^\|\s*\*\*([a-z0-9_]+_d)\*\*\s*\|")
DOC_REL = Path("docs/docs-workload/10-architecture/50-services/01-daemon.md")
CMAKE_REL = Path("agent-workload/agentrt/daemons/CMakeLists.txt")


def find_root(start):
    cur = Path(start).resolve()
    for base in (cur, *cur.parents):
        if (base / CMAKE_REL).is_file() and (base / DOC_REL).is_file():
            return base
        for alt in (base / "agentrt", base / "agent-workload" / "agentrt"):
            cm = alt / "daemons" / "CMakeLists.txt"
            dc = base.parent / "docs" / "docs-workload" / "10-architecture" / "50-services" / "01-daemon.md"
            if cm.is_file() and dc.is_file():
                return base.parent if base.name == "agent-workload" else base
    return None


def cmake_daemons(path):
    names = []
    for line in path.read_text(encoding="utf-8").splitlines():
        hit = CMAKE_RE.match(line)
        if hit and hit.group(1) not in names:
            names.append(hit.group(1))
    return names


def doc_daemons(path):
    names = []
    in_table = False
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.startswith("## 服务清单"):
            in_table = True
            continue
        if in_table and line.startswith("## "):
            break
        if not in_table:
            continue
        hit = ROW_RE.match(line)
        if hit and hit.group(1) not in names:
            names.append(hit.group(1))
    return names


def main():
    root = None
    if len(sys.argv) > 2 and sys.argv[1] == "--root":
        root = Path(sys.argv[2])
    elif os.environ.get("AIRY_PROJECT_ROOT"):
        root = Path(os.environ["AIRY_PROJECT_ROOT"])
    else:
        root = find_root(Path(__file__).parent)
    if root is None:
        print("daemon-manifest: cannot locate project root", file=sys.stderr)
        return 2
    cmake_path = root / CMAKE_REL
    doc_path = root / DOC_REL
    if not doc_path.is_file() and (root / "agentrt" / "daemons" / "CMakeLists.txt").is_file():
        doc_path = root / "agentrt" / DOC_REL
        cmake_path = root / "agentrt" / "daemons" / "CMakeLists.txt"
    if not cmake_path.is_file() or not doc_path.is_file():
        print(f"daemon-manifest: missing inputs under {root}", file=sys.stderr)
        return 2
    cmake_names = sorted(cmake_daemons(cmake_path))
    doc_names = sorted(doc_daemons(doc_path))
    print(f"daemon-manifest: cmake={len(cmake_names)} doc={len(doc_names)}")
    if len(cmake_names) != 14:
        print(f"daemon-manifest: expected 14 cmake daemons, got {len(cmake_names)}", file=sys.stderr)
        return 1
    if set(cmake_names) != set(doc_names):
        missing = sorted(set(cmake_names) - set(doc_names))
        extra = sorted(set(doc_names) - set(cmake_names))
        print(f"daemon-manifest: cmake-only={missing} doc-only={extra}", file=sys.stderr)
        return 1
    print("daemon-manifest: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
