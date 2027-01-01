"""Rule engine for engineering-standard policy checks (closed-loop, ratchet).

Each rule returns {relative_path: violation_count}. A count greater than the
recorded ratchet baseline fails the gate; reductions are allowed and should
be converged into the baseline separately.
"""
from __future__ import annotations

import os
import re
from pathlib import Path

SRC_EXTS = {".c", ".h", ".py", ".go", ".rs", ".ts"}
C_EXTS = {".c", ".h"}
SKIP_PARTS = {
    "tests", "test", "target", "node_modules", "build", "generated",
    "third_party", "vendor", "dist", ".venv", "__pycache__",
}
SOURCE_ROOTS = (
    "agent-workload/agentrt/daemons",
    "agent-workload/agentrt/atoms",
    "agent-workload/agentrt/commons",
    "agent-workload/agentrt/gateway",
    "agent-workload/agentrt/heapstore",
    "agent-workload/agentrt/protocols",
    "agent-workload/agentrt/tools",
    "agent-workload/sdk/sdk-python/agentrt",
    "agent-workload/sdk/sdk-go",
    "agent-workload/sdk/sdk-rust/src",
    "agent-workload/sdk/sdk-typescript/src",
)
DOC_SCOPE = (
    "agent-workload/agentrt/README.md",
    "agent-workload/agentrt/README_zh.md",
    "agent-workload/agentrt/CONTRIBUTING.md",
    "agent-workload/agentrt/SECURITY.md",
    "agent-workload/agentrt/SUPPORT.md",
)

_FN_PAT = re.compile(
    r"^(?:static\s+|inline\s+|const\s+|unsigned\s+|struct\s+\w+\s+|"
    r"enum\s+\w+\s+)*[A-Za-z_][\w\s\*]*?\b([A-Za-z_]\w*)\s*\([^;]*\)\s*\{?\s*$"
)
_LOCAL_PAT = re.compile(
    r"^\s{4,}(?:const\s+|static\s+|struct\s+\w+\s+|unsigned\s+|enum\s+\w+\s+)?"
    r"[A-Za-z_]\w*(?:\s+\w+)?\s*\*?\s*[A-Za-z_]\w*\s*(?:=|;|\[|,)"
)
_TODO_PAT = re.compile(r"\b(TODO|FIXME)\b")
_TODO_REF = re.compile(r"(#\d+|ISSUE|issue|B\d+-\d+|TODO\([^)]+\)|FIXME\([^)]+\))")
_TERM_PAT = re.compile(r"\b(master|slave|blacklist|whitelist)\b", re.I)
_SECRET_PAT = re.compile(
    r"(AKIA[0-9A-Z]{16}|ghp_[A-Za-z0-9]{30,}|-----BEGIN [A-Z ]*PRIVATE KEY-----)"
)
_ERR_PAT = re.compile(r"\bAIRY_ERR_[A-Z0-9_]+\b")
_LINK_PAT = re.compile(r"\[[^\]]*\]\(([^)#\s]+)(?:#[^)]*)?\)")
_LEGACY_LOG_PAT = re.compile(r"\bLOG_(ERROR|WARN|INFO|DEBUG|TRACE|CRITICAL|FATAL)\b")


def _rel(root: Path, path: Path) -> str:
    return path.relative_to(root).as_posix()


def _skipped(root: Path, path: Path) -> bool:
    rel = path.relative_to(root)
    return any(part in SKIP_PARTS for part in rel.parts)


def iter_files(root: Path, exts=SRC_EXTS):
    for base in SOURCE_ROOTS:
        d = root / base
        if not d.is_dir():
            continue
        for p in sorted(d.rglob("*")):
            if p.is_file() and p.suffix in exts and not _skipped(root, p):
                yield p


def _text(path: Path) -> str:
    return path.read_text(encoding="utf-8", errors="ignore")


def check_spdx(root: Path, _th):
    out = {}
    for p in iter_files(root):
        head = "\n".join(_text(p).splitlines()[:10])
        if "SPDX-License-Identifier" not in head:
            out[_rel(root, p)] = 1
    return out


def check_license_meta(root: Path, _th):
    required = (
        "agent-workload/agentrt/LICENSE",
        "agent-workload/agentrt/LICENSES/MIT.txt",
        "agent-workload/agentrt/README.md",
        "agent-workload/agentrt/README_zh.md",
    )
    return {r: 1 for r in required if not (root / r).is_file()}


def check_todo_issue(root: Path, _th):
    out = {}
    for p in iter_files(root):
        n = 0
        for line in _text(p).splitlines():
            if _TODO_PAT.search(line) and not _TODO_REF.search(line):
                n += 1
        if n:
            out[_rel(root, p)] = n
    return out


def check_if0(root: Path, _th):
    out = {}
    pat = re.compile(r"^\s*#\s*if\s+0\b")
    for p in iter_files(root, C_EXTS):
        n = sum(1 for line in _text(p).splitlines() if pat.match(line))
        if n:
            out[_rel(root, p)] = n
    return out


def check_fatal_assert(root: Path, _th):
    out = {}
    pat = re.compile(r"\b(BUG|BUG_ON)\s*\(|panic!\(")
    for p in iter_files(root, C_EXTS):
        n = sum(1 for line in _text(p).splitlines() if pat.search(line))
        if n:
            out[_rel(root, p)] = n
    return out


def check_terms(root: Path, _th):
    out = {}
    for p in iter_files(root):
        n = sum(1 for line in _text(p).splitlines() if _TERM_PAT.search(line))
        if n:
            out[_rel(root, p)] = n
    return out


def check_guard_format(root: Path, _th):
    out = {}
    cf = root / "agent-workload/agentrt/.clang-format"
    if not cf.is_file():
        out["agent-workload/agentrt/.clang-format"] = 1
    else:
        text = _text(cf)
        if not re.search(r"^SortIncludes:\s*(false|Never)\s*$", text, re.M):
            out["agent-workload/agentrt/.clang-format"] = 1
    for p in iter_files(root, {".h"}):
        head = _text(p)[:2000]
        if "#pragma once" not in head and "#ifndef" not in head:
            out[_rel(root, p)] = 1
    return out


def check_macro_dowhile(root: Path, _th):
    out = {}
    for p in iter_files(root, C_EXTS):
        lines = _text(p).splitlines()
        i = 0
        while i < len(lines):
            line = lines[i]
            if re.match(r"^\s*#\s*define\s+\w+\([^)]*\)", line):
                block = [line]
                j = i
                while j < len(lines) - 1 and lines[j].rstrip().endswith("\\"):
                    j += 1
                    block.append(lines[j])
                j += 1
                joined = "\n".join(block)
                if len(block) > 1 and "{" in joined and not re.search(r"\bdo\s*\{", joined):
                    out[_rel(root, p)] = out.get(_rel(root, p), 0) + 1
                i = j
            else:
                i += 1
    return out


def check_format_basic(root: Path, _th):
    out = {}
    for p in iter_files(root):
        n = sum(1 for line in _text(p).splitlines() if line != line.rstrip(" \t"))
        if n:
            out[_rel(root, p)] = n
    return out


def _scan_c_functions(p: Path):
    lines = _text(p).splitlines()
    i = 0
    while i < len(lines):
        m = _FN_PAT.match(lines[i])
        bad_kw = lines[i].strip().startswith(
            ("if", "for", "while", "switch", "return", "sizeof", "#", "typedef")
        )
        if not m or bad_kw:
            i += 1
            continue
        name = m.group(1)
        j = i + 1
        if "{" not in lines[i]:
            while j < len(lines) and not lines[j].strip():
                j += 1
            if j >= len(lines) or not lines[j].strip().startswith("{"):
                i += 1
                continue
        depth = 0
        started = False
        end = None
        k = i
        while k < len(lines):
            depth += lines[k].count("{") - lines[k].count("}")
            if "{" in lines[k]:
                started = True
            if started and depth <= 0:
                end = k
                break
            k += 1
        if end is None:
            i += 1
            continue
        yield name, i, end, lines
        i = end + 1


def check_fn_size(root: Path, th):
    out = {}
    max_lines = int(th.get("STD_FN_MAX_LINES", 80))
    max_locals = int(th.get("STD_FN_MAX_LOCALS", 10))
    for p in iter_files(root, {".c"}):
        n = 0
        for _name, start, end, lines in _scan_c_functions(p):
            size = end - start + 1
            body = "\n".join(lines[start + 1:end])
            locals_ = len(_LOCAL_PAT.findall(body) or [])
            if size > max_lines or locals_ > max_locals:
                n += 1
        if n:
            out[_rel(root, p)] = n
    return out


def check_naming(root: Path, th):
    out = {}
    max_full = int(th.get("STD_FN_NAME_MAX", 30))
    max_act = int(th.get("STD_FN_ACTION_MAX", 15))
    for p in iter_files(root, {".c"}):
        n = 0
        for name, _s, _e, _l in _scan_c_functions(p):
            if (
                len(name) > max_full
                or not re.match(r"^[a-z][a-z0-9_]*$", name)
                or len(name.split("_")[-1]) > max_act
            ):
                n += 1
        if n:
            out[_rel(root, p)] = n
    return out


def check_error_code(root: Path, _th):
    out = {}
    for p in iter_files(root):
        n = len(_ERR_PAT.findall(_text(p)))
        if n:
            out[_rel(root, p)] = n
    return out


def check_orchestration(root: Path, _th):
    import yaml

    out = {}
    for p in sorted(root.rglob("*compose*.y*ml")):
        if not p.is_file() or _skipped(root, p):
            continue
        rel = _rel(root, p)
        try:
            data = yaml.safe_load(_text(p)) or {}
        except Exception:
            out[rel] = out.get(rel, 0) + 1
            continue
        for svc in (data.get("services") or {}).values():
            if not isinstance(svc, dict):
                continue
            ctx = (svc.get("build") or {}).get("context") if isinstance(svc.get("build"), dict) else None
            if isinstance(ctx, str) and not ctx.startswith(("http", "$")):
                if not (p.parent / ctx).resolve().exists():
                    out[rel] = out.get(rel, 0) + 1
            for ef in svc.get("env_file") or []:
                name = ef if isinstance(ef, str) else ef.get("path", "")
                if name and not name.startswith("$") and not (p.parent / name).exists():
                    out[rel] = out.get(rel, 0) + 1
    return out


def check_obfuscation(root: Path, _th):
    out = {}
    pat = re.compile(r"\\u[0-9A-Fa-f]{4}")
    for p in iter_files(root):
        n = len(pat.findall(_text(p)))
        if n:
            out[_rel(root, p)] = n
    return out


def check_include_hygiene(root: Path, _th):
    out = {}
    pat = re.compile(r'^\s*#\s*include\s+"([^"]+)"')
    for p in iter_files(root, C_EXTS):
        seen = set()
        n = 0
        for line in _text(p).splitlines():
            m = pat.match(line)
            if not m:
                continue
            if m.group(1) in seen:
                n += 1
            seen.add(m.group(1))
        if n:
            out[_rel(root, p)] = n
    return out


def check_secrets(root: Path, _th):
    out = {}
    for p in iter_files(root):
        n = sum(1 for line in _text(p).splitlines() if _SECRET_PAT.search(line))
        if n:
            out[_rel(root, p)] = n
    return out


def check_doc_links(root: Path, _th):
    out = {}
    for rel in DOC_SCOPE:
        p = root / rel
        if not p.is_file():
            continue
        n = 0
        for m in _LINK_PAT.finditer(_text(p)):
            href = m.group(1)
            if href.startswith(("http://", "https://", "mailto:", "computer://")):
                continue
            if not os.path.exists(os.path.normpath(str(p.parent / href))):
                n += 1
        if n:
            out[rel] = n
    return out


def check_legacy_log(root: Path, _th):
    """B11-11：memoryrovol 日志宏已收敛到 AIRY_LOG_*，禁止旧 LOG_* 回流。"""
    out = {}
    base = root / "agent-workload/products/memoryrovol"
    if not base.is_dir():
        return out
    for p in sorted(base.rglob("*")):
        if not p.is_file() or p.suffix not in C_EXTS or "tests" in p.parts:
            continue
        n = len(_LEGACY_LOG_PAT.findall(_text(p)))
        if n:
            out[_rel(root, p)] = n
    return out


RULES = {
    "spdx": check_spdx,
    "license-meta": check_license_meta,
    "todo-issue": check_todo_issue,
    "if0": check_if0,
    "fatal-assert": check_fatal_assert,
    "terms": check_terms,
    "guard-format": check_guard_format,
    "macro-dowhile": check_macro_dowhile,
    "format-basic": check_format_basic,
    "fn-size": check_fn_size,
    "naming": check_naming,
    "error-code": check_error_code,
    "orchestration": check_orchestration,
    "obfuscation": check_obfuscation,
    "include-hygiene": check_include_hygiene,
    "secrets": check_secrets,
    "doc-links": check_doc_links,
    "legacy-log": check_legacy_log,
}
