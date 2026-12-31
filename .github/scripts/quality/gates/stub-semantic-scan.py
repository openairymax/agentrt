#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""G6 语义桩扫描：空体/恒成功函数、平台分支恒成功、无注解 AIRY_ENOSYS。"""

import argparse
import pathlib
import re
import sys
import tempfile

FUNC_RE = re.compile(
    r"(?m)^[A-Za-z_][A-Za-z0-9_\s\*]*?\b([A-Za-z_]\w*)\s*\(([^;{}]*)\)\s*\{")
CAST_RE = re.compile(r"\(void\)\s*[A-Za-z_]\w*\s*;")
SUCCESS_RE = re.compile(
    r"return\s+(?:0|AIRY_EOK|AIRY_OK|CHANNEL_OK|true)\s*;")
PLAT_RE = re.compile(
    r"#\s*if(?:def)?\s+[^\n]*(?:_WIN32|WIN32|__APPLE__|__linux__|__unix__|_MSC_VER)"
    r"[^\n]*\n\s*return\s+(?:0|AIRY_EOK|AIRY_OK|CHANNEL_OK|true)\s*;")
ALLOW_RE = re.compile(
    r"STUB-ALLOW:\s*(\S.*?);\s*expires=(v\d+\.\d+\.\d+)")
KEYWORDS = {"if", "for", "while", "switch", "sizeof", "return"}


def strip_comments(text):
    out = []
    i, n = 0, len(text)
    while i < n:
        if text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", text[i:j]))
            i = j
        elif text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


def match_brace(text, start):
    depth = 0
    for i in range(start, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return i
    return len(text) - 1


def scan_file(path, rel):
    raw = path.read_text(encoding="utf-8", errors="ignore")
    clean = strip_comments(raw)
    hits = []
    ranges = []
    for m in FUNC_RE.finditer(clean):
        name = m.group(1)
        if name in KEYWORDS:
            continue
        open_pos = clean.find("{", m.end() - 1)
        close_pos = match_brace(clean, open_pos)
        body = clean[open_pos + 1:close_pos]
        line = clean.count("\n", 0, m.start()) + 1
        ranges.append((m.start(), close_pos, name))
        slim = CAST_RE.sub("", body).strip()
        if slim == "" or SUCCESS_RE.fullmatch(slim):
            hits.append((rel, line, "trivial-success", name,
                         "函数体为空或仅恒成功返回"))
            continue
        pm = PLAT_RE.search(raw[open_pos + 1:close_pos])
        if pm:
            pline = raw.count("\n", 0, open_pos + 1 + pm.start()) + 1
            hits.append((rel, pline, "platform-success", name,
                         "平台分支恒成功且无副作用"))
    lines = raw.splitlines()
    for idx, line_text in enumerate(lines, 1):
        if "return AIRY_ENOSYS" not in line_text:
            continue
        window = "\n".join(lines[max(0, idx - 3):idx])
        am = ALLOW_RE.search(window)
        sym = "unknown"
        pos = sum(len(x) + 1 for x in lines[:idx - 1])
        for start, end, name in ranges:
            if start <= pos <= end:
                sym = name
                break
        if not am or not am.group(1).strip():
            hits.append((rel, idx, "enosys-unmarked", sym,
                         "AIRY_ENOSYS 缺少 STUB-ALLOW 理由与 expires=vX.Y.Z"))
    return hits


def collect(agentrt, products):
    files = []
    for mod in ("atoms", "commons", "daemons", "gateway", "heapstore",
                "protocols", "tools"):
        d = agentrt / mod
        if not d.is_dir():
            raise SystemExit(f"missing module tree: {d}")
        files += [p for p in d.rglob("*") if p.suffix in (".c", ".h")
                  and "/tests/" not in p.as_posix()]
    for prod in ("cupolas", "canary", "cognition", "gateway-dispatch",
                 "language-policy"):
        d = products / prod
        if not d.is_dir():
            raise SystemExit(f"missing product tree: {d}")
        files += [p for p in d.rglob("*") if p.suffix in (".c", ".h")
                  and "/tests/" not in p.as_posix()]
    hits = []
    for p in sorted(files):
        if p.is_file():
            rel = p.relative_to(agentrt).as_posix() if str(p).startswith(
                str(agentrt)) else "products/" + p.relative_to(products).as_posix()
            hits += scan_file(p, rel)
    return hits


def load_baseline(path):
    keys = set()
    path = pathlib.Path(path) if path else None
    if not path or not path.is_file():
        return keys
    for line in path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            keys.add(line)
    return keys


def selftest():
    with tempfile.TemporaryDirectory() as tmp:
        p = pathlib.Path(tmp) / "stub.c"
        p.write_text(
            "int ok_stub(void){ (void)x; return 0; }\n"
            "int plat_stub(void){\n#if defined(_WIN32)\n return AIRY_EOK;\n#else\n return 1;\n#endif\n}\n"
            "int enosys_stub(void){ return AIRY_ENOSYS; }\n",
            encoding="utf-8")
        rules = {h[2] for h in scan_file(p, "stub.c")}
        assert rules == {"trivial-success", "platform-success", "enosys-unmarked"}, rules
    print("stub-semantic-scan selftest PASS")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--agentrt")
    ap.add_argument("--products")
    ap.add_argument("--baseline")
    ap.add_argument("--dump-baseline", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.selftest:
        selftest()
        return 0
    if not args.agentrt or not args.products:
        ap.error("--agentrt and --products are required")
    hits = collect(pathlib.Path(args.agentrt).resolve(),
                   pathlib.Path(args.products).resolve())
    if args.dump_baseline:
        for rel, _line, rule, sym, _msg in sorted(hits):
            print(f"{rel}|{rule}|{sym}")
        return 0
    base = load_baseline(args.baseline)
    bad = [h for h in hits if f"{h[0]}|{h[2]}|{h[3]}" not in base]
    for rel, line, rule, sym, msg in bad:
        print(f"::{rule}::{rel}:{line}: {sym}: {msg}")
    if bad:
        print(f"semantic stub violations: {len(bad)}")
        return 1
    print(f"semantic stub scan PASS (baseline={len(base)}, hits={len(hits)})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
