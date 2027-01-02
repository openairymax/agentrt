#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""路由台账：gateway 注册路由与受标文档 / SDK 端点常量求差。"""

import argparse
import ast
import json
import pathlib
import re
import sys
import tempfile

HTTP_ROW_RE = re.compile(r'\{"[A-Z]+",\s*"([^"]+)",')
MACRO_RE = re.compile(r'#define\s+(GW_SSE_RUN_STREAM_PATH)\s+"([^"]+)"')
RPC_RE = re.compile(r'strcmp\((?:public_)?method,\s*"([a-z][a-z0-9_.-]*)"\)')
STRDUP_RE = re.compile(r'AIRY_STRDUP\("([a-z][a-z0-9_]*(?:\.[a-z0-9_]+)+)"\)')
PATH_RE = re.compile(r'(?<![A-Za-z0-9_:=])/(?:api/)?v1/[A-Za-z0-9_/{}-]+|/(?:jsonrpc|openclaw|mcp|a2a)\b')
MAP_RE = re.compile(r"'([a-z][a-z0-9_]*\.[a-z0-9_.]+)':\s*(?:'([^']+)'|null)")
SDK_PATH_RE = re.compile(r'["\'](/api/v1/[A-Za-z0-9_/{}-]+)["\']')
DOC_CALL_RE = re.compile(
    r"(?:sendRequest|send_request|rpc|invoke)\s*\(\s*['\"]"
    r"([a-z][a-z0-9_]*\.[a-z0-9_.]+)['\"]")
DOC_ARG_RE = re.compile(
    r"[Rr]PC method[^\"'\n]*['\"]([a-z][a-z0-9_]*\.[a-z0-9_.]+)['\"]")
DOC_FILES = (
    "30-interfaces/70-toolkit/01-protocol-guide.md",
    "140-application-development/01-sdk/README.md",
)


def manifest_methods(agentrt):
    p = agentrt / "gateway" / ".manifest"
    if not p.is_file():
        return set()
    data = json.loads(p.read_text(encoding="utf-8"))
    methods = set()
    for ns in data.get("namespaces", []):
        prefix = ns.get("prefix") or ns.get("ns")
        for cap in ns.get("caps", []):
            if prefix and cap.get("name"):
                methods.add(f"{prefix}.{cap['name']}")
    return methods


def registered(agentrt):
    http, rpc = set(), manifest_methods(agentrt)
    gw = agentrt / "gateway" / "src"
    for p in gw.rglob("*"):
        if not p.is_file() or p.suffix not in (".c", ".h"):
            continue
        text = p.read_text(encoding="utf-8", errors="ignore")
        for m in MACRO_RE.finditer(text):
            http.add(m.group(2))
        for line in text.splitlines():
            if "#define" in line:
                continue
            for m in HTTP_ROW_RE.finditer(line):
                http.add(m.group(1))
            for m in RPC_RE.finditer(line):
                rpc.add(m.group(1))
            for m in STRDUP_RE.finditer(line):
                rpc.add(m.group(1))
    http.discard("*")
    return http, rpc


def doc_paths(docs_root):
    refs = {}
    for rel in DOC_FILES:
        p = docs_root / rel
        if not p.is_file():
            continue
        for line in p.read_text(encoding="utf-8", errors="ignore").splitlines():
            for m in PATH_RE.finditer(line):
                refs.setdefault(m.group(0), rel)
    return refs


def sdk_endpoints(workload):
    paths, methods = {}, {}
    ts_dir = workload / "sdk" / "sdk-typescript" / "src"
    for p in sorted(ts_dir.rglob("*.ts")) if ts_dir.is_dir() else []:
        rel = p.relative_to(workload).as_posix()
        # syscall.ts 的表是「SDK 逻辑系统调用名 → 网关 JSON-RPC 方法」，
        # 左侧是本地命名空间（不上线），只有非空右侧才是线协议方法。
        alias_keys_are_local = p.name == "syscall.ts"
        for line in p.read_text(encoding="utf-8", errors="ignore").splitlines():
            if "//" in line:
                line = line.split("//", 1)[0]
            for m in MAP_RE.finditer(line):
                if not alias_keys_are_local:
                    methods.setdefault(m.group(1), rel)
                if m.group(2):
                    methods.setdefault(m.group(2), rel)
            if p.name in ("protocol.ts", "syscall.ts", "config.ts"):
                for m in SDK_PATH_RE.finditer(line):
                    paths.setdefault(m.group(1), rel)
    py_dir = workload / "sdk" / "sdk-python" / "agentrt"
    for name in ("protocol.py", "syscall.py"):
        p = py_dir / name
        if not p.is_file():
            continue
        rel = p.relative_to(workload).as_posix()
        for line in p.read_text(encoding="utf-8", errors="ignore").splitlines():
            s = line.strip()
            if s.startswith("#") or s.startswith('"""') or s.startswith("'''"):
                continue
            if "url = f" in line or "URL" in line:
                for m in SDK_PATH_RE.finditer(line):
                    paths.setdefault(m.group(1), rel)
    return paths, methods


def _doc_refs(text, refs, rel):
    for line in text.splitlines():
        for rx in (DOC_CALL_RE, DOC_ARG_RE):
            for m in rx.finditer(line):
                refs.setdefault(m.group(1), rel)


def sdk_doc_methods(workload):
    refs = {}
    sdk = workload / "sdk"
    ts_dir = sdk / "sdk-typescript" / "src"
    if ts_dir.is_dir():
        for p in sorted(ts_dir.rglob("*.ts")):
            text = p.read_text(encoding="utf-8", errors="ignore")
            comments = "\n".join(
                m.group(0) for m in re.finditer(r"/\*.*?\*/|//[^\n]*", text, re.S))
            _doc_refs(comments, refs, p.relative_to(workload).as_posix())
    py_dir = sdk / "sdk-python" / "agentrt"
    if py_dir.is_dir():
        for p in sorted(py_dir.rglob("*.py")):
            try:
                tree = ast.parse(p.read_text(encoding="utf-8", errors="ignore"))
            except SyntaxError:
                continue
            docs = []
            for node in ast.walk(tree):
                if isinstance(node, (ast.Module, ast.ClassDef,
                                     ast.AsyncFunctionDef, ast.FunctionDef)):
                    d = ast.get_docstring(node)
                    if d:
                        docs.append(d)
            _doc_refs("\n".join(docs), refs, p.relative_to(workload).as_posix())
    if sdk.is_dir():
        for p in sorted(sdk.rglob("*.md")):
            text = p.read_text(encoding="utf-8", errors="ignore")
            for block in re.findall(r"```[^\n]*\n(.*?)```", text, re.S):
                _doc_refs(block, refs, p.relative_to(workload).as_posix())
    return refs


def check(agentrt, workload, docs_root):
    http, rpc = registered(agentrt)
    dp = doc_paths(docs_root)
    sp, sm = sdk_endpoints(workload)
    dm = sdk_doc_methods(workload)
    bad = []
    for ref, src in sorted(dp.items()):
        if ref not in http and ref not in rpc:
            bad.append((src, "doc-path", ref))
    for ref, src in sorted(sp.items()):
        if ref not in http:
            bad.append((src, "sdk-path", ref))
    for ref, src in sorted(sm.items()):
        if ref not in rpc and ref not in http:
            bad.append((src, "sdk-method", ref))
    for ref, src in sorted(dm.items()):
        if ref not in rpc and ref not in http:
            bad.append((src, "sdk-doc-method", ref))
    return bad


def selftest():
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        gw = root / "agentrt" / "gateway" / "src"
        gw.mkdir(parents=True)
        (gw / "r.c").write_text(
            '#define GW_SSE_RUN_STREAM_PATH "/api/v1/agent/run/stream"\n'
            'static const r[] = {{"POST", "/", h, 0, 1},'
            '{"GET", "/v1/models", g, 0, 1}};\n'
            'if (strcmp(method, "airy_sys_task_submit") == 0) {}\n')
        (root / "agentrt" / "gateway" / ".manifest").write_text(
            '{"namespaces":[{"ns":"tool","caps":[{"name":"execute_tool"}]}]}')
        docs = root / "docs" / "30-interfaces" / "70-toolkit"
        docs.mkdir(parents=True)
        (docs / "01-protocol-guide.md").write_text(
            "端点 `/v1/messages` 与 `/v1/models` 以及 `/api/v1/agent/run/stream`\n")
        sdk = root / "workload" / "sdk" / "sdk-typescript" / "src"
        sdk.mkdir(parents=True)
        (sdk / "syscall.ts").write_text(
            "const M = {\n  'skill.execute': 'tool.execute_tool',\n"
            "  'task.submit': 'airy_sys_task_submit',\n"
            "  'memory.write': 'mem.missing',\n};\n")
        (sdk / "protocol.ts").write_text(
            "/**\n * await client.sendRequest('tool.execute_tool', {});\n"
            " * await client.sendRequest('ghost.method', {});\n */\n"
            "export const ok = 'tool.execute_tool';\n")
        bad = check(root / "agentrt", root / "workload", root / "docs")
        refs = {b[2] for b in bad}
        assert refs == {"/v1/messages", "mem.missing", "ghost.method"}, bad
    print("route-inventory-check selftest PASS")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--agentrt")
    ap.add_argument("--workload")
    ap.add_argument("--docs-root")
    ap.add_argument("--baseline")
    ap.add_argument("--dump-baseline", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.selftest:
        selftest()
        return 0
    for req in ("agentrt", "workload", "docs_root"):
        if not getattr(args, req):
            ap.error(f"--{req.replace('_', '-')} is required")
    bad = check(pathlib.Path(args.agentrt).resolve(),
                pathlib.Path(args.workload).resolve(),
                pathlib.Path(args.docs_root).resolve())
    if args.dump_baseline:
        for src, kind, ref in bad:
            print(f"{src}|{kind}|{ref}")
        return 0
    base = set()
    if args.baseline and pathlib.Path(args.baseline).is_file():
        base = {l.strip() for l in pathlib.Path(args.baseline).read_text(
            encoding="utf-8").splitlines()
            if l.strip() and not l.startswith("#")}
    new = [b for b in bad if f"{b[0]}|{b[1]}|{b[2]}" not in base]
    for src, kind, ref in new:
        print(f"::{kind}::{src}: unregistered {ref}")
    if new:
        print(f"route inventory drift: {len(new)} new / {len(bad)} total")
        return 1
    print(f"route inventory PASS (baseline={len(base)}, drift={len(bad)})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
