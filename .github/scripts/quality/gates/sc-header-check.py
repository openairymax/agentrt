#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
# [SC] 共享契约头逐字节镜像校验，以及 IPC 文档字段数与结构体一致性校验。

import hashlib
import json
import os
import re
import sys
from pathlib import Path

MIRROR_REL = Path("commons/include/linux/airymax")
KERNEL_REL = Path("agent-linux/kernel/include/uapi/linux/airymax")
README_REL = Path("docs/docs-workload/30-interfaces/06-ipc/README.md")
L2_REL = Path("docs/docs-workload/30-interfaces/05-runtime-interfaces/02-l2-service-protocol.md")
FIELD_RE = re.compile(r"^\|\s*`([a-z0-9_]+)(?:\[\d+\])?`\s*\|")


def find_root(start):
    cur = Path(start).resolve()
    for base in (cur, *cur.parents):
        for mirror in (
            base / "agent-workload" / "agentrt" / MIRROR_REL,
            base / "agentrt" / MIRROR_REL,
            base / MIRROR_REL,
        ):
            if mirror.is_dir() and (base / README_REL).is_file():
                return base
            if mirror.is_dir() and (base.parent / "docs" / README_REL).is_file():
                return base.parent
    return None


def sha256_of(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def struct_fields(header_text):
    block = re.search(r"struct airy_ipc_msg_hdr\s*\{(.*?)\}\s*AIRY_ALIGNED", header_text, re.S)
    if not block:
        return []
    fields = []
    for line in block.group(1).splitlines():
        line = line.split("/*", 1)[0].strip().rstrip(";")
        if not line:
            continue
        name = line.split()[-1]
        fields.append(name.split("[", 1)[0])
    return fields


def table_fields(text):
    names = []
    for line in text.splitlines():
        hit = FIELD_RE.match(line)
        if hit and hit.group(1) not in names:
            names.append(hit.group(1))
    return names


def check_headers(root, manifest):
    mirror = next((p for p in (
        root / "agent-workload" / "agentrt" / MIRROR_REL,
        root / "agentrt" / MIRROR_REL,
        root / MIRROR_REL,
    ) if p.is_dir()), None)
    if mirror is None:
        print("sc-header: cannot locate agentrt mirror directory", file=sys.stderr)
        return False
    kernel = root / KERNEL_REL
    ok = True
    for entry in sorted(manifest, key=lambda item: item["name"]):
        name = entry["name"]
        expected = entry["digest"]
        path = mirror / name
        if not path.is_file():
            print(f"sc-header: missing {name} in agentrt mirror", file=sys.stderr)
            ok = False
            continue
        got = sha256_of(path)
        if got != expected:
            print(f"sc-header: {name} hash mismatch in agentrt mirror", file=sys.stderr)
            ok = False
        if kernel.is_dir():
            kpath = kernel / name
            if not kpath.is_file() or sha256_of(kpath) != expected:
                print(f"sc-header: {name} hash mismatch in kernel mirror", file=sys.stderr)
                ok = False
    return ok


def check_ipc_docs(root, fields):
    candidates = (root / README_REL, root.parent / README_REL)
    readme = next((p for p in candidates if p.is_file()), None)
    l2_candidates = (root / L2_REL, root.parent / L2_REL)
    l2 = next((p for p in l2_candidates if p.is_file()), None)
    if readme is None or l2 is None:
        print("sc-header: missing IPC contract documents", file=sys.stderr)
        return False
    readme_text = readme.read_text(encoding="utf-8")
    l2_fields = table_fields(l2.read_text(encoding="utf-8"))
    if len(fields) != 11 or sorted(l2_fields) != sorted(fields):
        print(f"sc-header: ipc doc field mismatch header={len(fields)} l2={sorted(l2_fields)}", file=sys.stderr)
        return False
    if "AIRY_ALIGNED(64)" not in readme_text or "reserved[84]" in readme_text:
        print("sc-header: README layout marker or stale reserved size", file=sys.stderr)
        return False
    readme_fields = struct_fields(readme_text)
    if sorted(readme_fields) != sorted(fields):
        print(f"sc-header: README struct fields {readme_fields} != header {fields}", file=sys.stderr)
        return False
    return True


def main():
    if len(sys.argv) > 2 and sys.argv[1] == "--root":
        root = Path(sys.argv[2])
    elif os.environ.get("AIRY_PROJECT_ROOT"):
        root = Path(os.environ["AIRY_PROJECT_ROOT"])
    else:
        root = find_root(Path(__file__).parent)
    if root is None:
        print("sc-header: cannot locate project root", file=sys.stderr)
        return 2
    manifest = json.loads((Path(__file__).parent / "sc-header-manifest.json").read_text(encoding="utf-8"))
    mirror = next((p for p in (
        root / "agent-workload" / "agentrt" / MIRROR_REL,
        root / "agentrt" / MIRROR_REL,
        root / MIRROR_REL,
    ) if p.is_dir()), None)
    if mirror is None or not (mirror / "ipc.h").is_file():
        print("sc-header: missing ipc.h", file=sys.stderr)
        return 2
    fields = struct_fields((mirror / "ipc.h").read_text(encoding="utf-8"))
    ok = check_headers(root, manifest) and check_ipc_docs(root, fields)
    if not ok:
        return 1
    print(f"sc-header: PASS ({len(manifest)} headers, {len(fields)} ipc fields)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
