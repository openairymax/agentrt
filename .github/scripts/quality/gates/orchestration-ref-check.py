#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""编排引用路径存在性：compose build/env_file/volumes/configs 与 helm values。"""

import argparse
import pathlib
import re
import sys
import tempfile

VAR_RE = re.compile(r"\$\{[^}]+\}")
CTX_RE = re.compile(r"^\s+context:\s*(\S+)")
DOCKERFILE_RE = re.compile(r"^\s+dockerfile:\s*(\S+)")
ENVFILE_RE = re.compile(r"^\s+env_file:\s*(.+)$")
SERVICE_RE = re.compile(r"^  [A-Za-z0-9_.-]+:\s*$")
LIST_ITEM_RE = re.compile(r"^\s+-\s+(.+)$")
CONFIG_FILE_RE = re.compile(r"^\s+file:\s*(\S+)")
HELM_RE = re.compile(
    r"^\s*([A-Za-z0-9_.-]*(?:file|path|script|config)[A-Za-z0-9_.-]*):\s*(\S+)")


def clean(val):
    return val.strip().strip('"').strip("'").split(" #", 1)[0].strip()


def exists_ref(base_dir, ref):
    if VAR_RE.search(ref):
        return True
    p = pathlib.Path(ref)
    target = p if p.is_absolute() else base_dir / p
    return target.exists()


def scan_compose(path, rel):
    out = []
    lines = path.read_text(encoding="utf-8", errors="ignore").splitlines()
    base = path.parent
    ctx = None
    mode = None
    for lineno, line in enumerate(lines, 1):
        if SERVICE_RE.match(line):
            ctx, mode = None, None
            continue
        m = CTX_RE.match(line)
        if m:
            ref = clean(m.group(1))
            ctx = pathlib.Path(ref) if pathlib.Path(ref).is_absolute() else base / ref
            if not exists_ref(base, ref):
                out.append((rel, "build.context", ref, lineno))
            continue
        m = DOCKERFILE_RE.match(line)
        if m:
            ref = clean(m.group(1))
            cbase = ctx if ctx is not None else base
            if not exists_ref(cbase, ref):
                out.append((rel, "build.dockerfile", ref, lineno))
            continue
        if line.strip() == "env_file:":
            mode = "env_file"
            continue
        m = ENVFILE_RE.match(line)
        if m:
            ref = clean(m.group(1))
            if ref and not ref.startswith("[") and not exists_ref(base, ref):
                out.append((rel, "env_file", ref, lineno))
            mode = None
            continue
        if line.strip() == "volumes:":
            mode = "volumes"
            continue
        if line.strip() == "configs:":
            mode = "configs"
            continue
        if re.match(r"^\s{0,2}[A-Za-z0-9_.-]+:\s*$", line):
            if not line.startswith("    "):
                mode = None
        m = CONFIG_FILE_RE.match(line)
        if m and mode == "configs":
            ref = clean(m.group(1))
            if not exists_ref(base, ref):
                out.append((rel, "configs.file", ref, lineno))
            continue
        m = LIST_ITEM_RE.match(line)
        if m and mode in ("volumes", "env_file"):
            item = clean(m.group(1))
            if mode == "env_file":
                if not exists_ref(base, item):
                    out.append((rel, "env_file", item, lineno))
                continue
            host = item.split(":", 1)[0]
            if not host.startswith(("./", "../", "/")):
                continue
            if host.startswith("/"):
                continue
            if not exists_ref(base, host):
                out.append((rel, "volumes", host, lineno))
    return out


def scan_values(path, rel):
    out = []
    for lineno, line in enumerate(
            path.read_text(encoding="utf-8", errors="ignore").splitlines(), 1):
        m = HELM_RE.match(line)
        if not m:
            continue
        ref = clean(m.group(2))
        if not ref or not (ref.startswith(("./", "../", "/"))):
            continue
        if not exists_ref(path.parent, ref):
            out.append((rel, "helm.path", ref, lineno))
    return out


def collect(workload_root):
    hits = []
    roots = [workload_root / "sdk" / "docker",
             workload_root / "tools" / "deploy"]
    for root in roots:
        if not root.is_dir():
            continue
        for p in sorted(root.rglob("*")):
            if not p.is_file():
                continue
            rel = p.relative_to(workload_root).as_posix()
            name = p.name
            if re.match(r"docker-compose.*\.(yml|yaml)$", name):
                hits += scan_compose(p, rel)
            elif name.startswith("values") and p.suffix in (".yml", ".yaml"):
                hits += scan_values(p, rel)
    return hits


def load_base(path):
    keys = set()
    if path and pathlib.Path(path).is_file():
        for line in pathlib.Path(path).read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#"):
                keys.add(line)
    return keys


def selftest():
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp) / "sdk" / "docker"
        root.mkdir(parents=True)
        (root / "ok.conf").write_text("x=1\n")
        (root / "docker-compose.yml").write_text(
            "services:\n  a:\n    build:\n      context: ../..\n"
            "      dockerfile: sdk/docker/Dockerfile.bad\n"
            "    env_file:\n      - ./ok.conf\n      - ./missing.env\n"
            "    volumes:\n      - ./ok.conf:/x\n      - ../nope:/y\n")
        hits = collect(pathlib.Path(tmp))
        kinds = {(h[1], h[2]) for h in hits}
        assert ("build.dockerfile", "sdk/docker/Dockerfile.bad") in kinds, hits
        assert ("env_file", "./missing.env") in kinds, hits
        assert ("volumes", "../nope") in kinds, hits
        assert len(hits) == 3, hits
    print("orchestration-ref-check selftest PASS")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--workload-root")
    ap.add_argument("--baseline")
    ap.add_argument("--dump-baseline", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.selftest:
        selftest()
        return 0
    if not args.workload_root:
        ap.error("--workload-root is required")
    hits = collect(pathlib.Path(args.workload_root).resolve())
    if args.dump_baseline:
        for rel, kind, ref, _line in sorted(hits):
            print(f"{rel}|{kind}|{ref}")
        return 0
    base = load_base(args.baseline)
    bad = [h for h in hits if f"{h[0]}|{h[1]}|{h[2]}" not in base]
    for rel, kind, ref, line in bad:
        print(f"::{kind}::{rel}:{line}: missing {ref}")
    if bad:
        print(f"orchestration broken refs: {len(bad)}")
        return 1
    print(f"orchestration refs PASS (baseline={len(base)}, hits={len(hits)})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
