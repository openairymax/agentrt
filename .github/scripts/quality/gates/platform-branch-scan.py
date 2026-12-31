#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""平台分支三态台账：实现 / 显式 ENOSYS / 空（info gate，不判红）。"""

import argparse
import json
import pathlib
import re
import sys
import tempfile

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from stub_scanlib import classify_body, iter_functions, strip_comments  # noqa: E402

MODS = ("atoms", "commons", "daemons", "gateway", "heapstore", "protocols", "tools")
PRODS = ("cupolas", "canary", "cognition", "gateway-dispatch", "language-policy")
MACROS = (
    (r"_WIN32|__WIN32__|\bWIN32\b|_MSC_VER", "win32"),
    (r"__APPLE__|__MACH__|TARGET_OS", "macos"),
    (r"__linux__|\blinux\b", "linux"),
    (r"__unix__|\b__unix\b", "unix"),
    (r"__ANDROID__", "android"),
    (r"__FreeBSD__", "freebsd"),
)
PLAT_FILE = re.compile(
    r"_(win32|win|windows|mac|macos|posix|linux|unix|android|ios)\.(c|h)$")
IF_RE = re.compile(r"^\s*#\s*(if|ifdef|ifndef|elif|else|endif)\b(.*)$")


def platform_of(expr):
    for pat, name in MACROS:
        if re.search(pat, expr):
            return name
    return None


def branch_state(lines):
    raw = "\n".join(lines)
    code = "\n".join(l for l in strip_comments(raw).splitlines()
                     if not l.lstrip().startswith("#"))
    has_glue = any(l.lstrip().startswith(("#include", "#define", "#pragma",
                                          "typedef", "struct"))
                   for l in raw.splitlines())
    state = classify_body(code)
    if state == "empty" and has_glue:
        return "implemented"
    return state


def scan_preprocessor(raw, rel):
    entries = []
    stack = []
    for lineno, line in enumerate(raw.splitlines(), 1):
        m = IF_RE.match(line)
        if not m:
            if stack:
                stack[-1]["branches"][-1][1].append(line)
            continue
        kind, rest = m.group(1), m.group(2)
        if kind in ("if", "ifdef", "ifndef"):
            plat = platform_of(rest) if kind != "ifndef" else None
            if stack:
                stack[-1]["depth"] += 1
                stack[-1]["branches"][-1][1].append(line)
            elif plat:
                stack.append({"platform": plat, "line": lineno, "depth": 0,
                              "branches": [[lineno, [], plat]]})
            continue
        if not stack:
            continue
        frame = stack[-1]
        if frame["depth"] > 0:
            if kind == "endif":
                frame["depth"] -= 1
            frame["branches"][-1][1].append(line)
            continue
        if kind in ("elif", "else"):
            if kind == "elif" and platform_of(rest) is None and rest.strip():
                pass
            frame["branches"].append([lineno, [], "other"])
        elif kind == "endif":
            for bline, blines, bplat in frame["branches"]:
                entries.append({
                    "file": rel, "line": bline, "kind": "preprocessor",
                    "platform": bplat, "function": None,
                    "state": branch_state(blines),
                })
            stack.pop()
    return entries


def scan_file(path, rel):
    raw = path.read_text(encoding="utf-8", errors="ignore")
    entries = scan_preprocessor(raw, rel)
    fm = PLAT_FILE.search(rel)
    if fm:
        clean = strip_comments(raw)
        for name, _start, open_pos, close_pos, line in iter_functions(clean):
            body = clean[open_pos + 1:close_pos]
            entries.append({
                "file": rel, "line": line, "kind": "platform-file",
                "platform": fm.group(1), "function": name,
                "state": classify_body(body),
            })
    return entries


def collect(agentrt, products):
    files = []
    for mod in MODS:
        d = agentrt / mod
        if not d.is_dir():
            raise SystemExit(f"missing module tree: {d}")
        files += [p for p in d.rglob("*") if p.suffix in (".c", ".h")
                  and "/tests/" not in p.as_posix()]
    for prod in PRODS:
        d = products / prod
        if not d.is_dir():
            raise SystemExit(f"missing product tree: {d}")
        files += [p for p in d.rglob("*") if p.suffix in (".c", ".h")
                  and "/tests/" not in p.as_posix()]
    entries = []
    for p in sorted(files):
        if not p.is_file():
            continue
        rel = (p.relative_to(agentrt).as_posix()
               if str(p).startswith(str(agentrt))
               else "products/" + p.relative_to(products).as_posix())
        entries += scan_file(p, rel)
    return entries


def selftest():
    with tempfile.TemporaryDirectory() as tmp:
        rt = pathlib.Path(tmp) / "agentrt"
        pr = pathlib.Path(tmp) / "products"
        for m in MODS:
            (rt / m).mkdir(parents=True)
        for p in PRODS:
            (pr / p).mkdir(parents=True)
        (rt / "commons" / "x.c").write_text(
            "int f(void){\n#if defined(_WIN32)\n x = 1;\n#else\n return 0;\n#endif\n}\n"
            "int g(void){\n#if defined(__APPLE__)\n return AIRY_ENOSYS;\n#endif\n}\n",
            encoding="utf-8")
        (rt / "commons" / "x_win32.c").write_text(
            "int h(void){ return 0; }\n", encoding="utf-8")
        entries = collect(rt, pr)
        states = {e["state"] for e in entries}
        assert {"implemented", "empty", "explicit-enosys"} <= states, entries
    print("platform-branch-scan selftest PASS")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--agentrt")
    ap.add_argument("--products")
    ap.add_argument("--out", default="-")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.selftest:
        selftest()
        return 0
    if not args.agentrt or not args.products:
        ap.error("--agentrt and --products are required")
    entries = collect(pathlib.Path(args.agentrt).resolve(),
                      pathlib.Path(args.products).resolve())
    summary = {"implemented": 0, "explicit-enosys": 0, "empty": 0,
               "files": len({e["file"] for e in entries})}
    for e in entries:
        summary[e["state"]] = summary.get(e["state"], 0) + 1
    doc = {"generated_by": "platform-branch-scan", "summary": summary,
           "entries": entries}
    out = json.dumps(doc, indent=1, ensure_ascii=False) + "\n"
    if args.out == "-":
        sys.stdout.write(out)
    else:
        pathlib.Path(args.out).write_text(out, encoding="utf-8")
        print(f"platform-branch ledger: {args.out} "
              f"(impl={summary['implemented']} enosys={summary['explicit-enosys']} "
              f"empty={summary['empty']})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
