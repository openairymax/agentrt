#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""Validate card receipts: every card carries a commit marker and referenced tests exist."""

import argparse
import pathlib
import re
import sys
import tempfile

CARD_RE = re.compile(r"^\*\*(B\d+-\d+)\b.*?\*\*(.*)$")
COMMIT_RE = re.compile(r"✔ commit\s+([0-9a-f]{7,40})")
TOKEN_RE = re.compile(r"`([^`\n]+)`")


def parse_cards(text):
    cards = {}
    cur = None
    for line in text.splitlines():
        m = CARD_RE.match(line)
        if m:
            cur = m.group(1)
            cards[cur] = [line]
        elif cur is not None:
            cards[cur].append(line)
    return cards


def card_commits(lines):
    found = []
    for line in lines:
        found.extend(COMMIT_RE.findall(line))
    return found


def test_tokens(lines):
    tokens = []
    for line in lines:
        if not line.startswith("- 判："):
            continue
        for token in TOKEN_RE.findall(line):
            t = token.strip().split(":", 1)[0]
            is_name = re.search(r"(^|/)test_[A-Za-z0-9_]+$", t) or t.endswith("_test")
            is_script = t.endswith((".py", ".sh")) and " " not in t and not t.startswith("..")
            if is_name or is_script:
                tokens.append(t)
    return tokens


def token_exists(root, token):
    if "/" in token:
        return (root / token).exists() or any(root.rglob(pathlib.Path(token).name))
    pattern = re.compile(r"\b" + re.escape(token) + r"\b")
    skip = {".git", "target", "node_modules", "build", "docs"}
    for path in root.rglob("*"):
        if not path.is_file() or any(part in skip for part in path.parts):
            continue
        if path.suffix not in (".c", ".h", ".py", ".sh", ".rs", ".ts", ".tsx", ".yml", ".yaml"):
            continue
        if path.name == token:
            return True
        try:
            if pattern.search(path.read_text(encoding="utf-8", errors="ignore")):
                return True
        except OSError:
            continue
    return False


def validate(doc, root, strict):
    cards = parse_cards(doc.read_text(encoding="utf-8"))
    errors = []
    missing = []
    for cid, lines in sorted(cards.items()):
        commits = card_commits(lines)
        if not commits:
            missing.append(cid)
            continue
        for tok in test_tokens(lines):
            if not token_exists(root, tok):
                errors.append(f"{cid}: referenced test not found: {tok}")
    if strict and missing:
        errors.append(f"{len(missing)} cards lack commit markers: {', '.join(missing[:8])}")
    return len(cards), missing, errors


def selftest():
    with tempfile.TemporaryDirectory() as tmp:
        root = pathlib.Path(tmp)
        (root / "tests").mkdir()
        (root / "tests" / "test_demo.c").write_text("int test_demo(void){return 0;}\n")
        doc = root / "plan.md"
        good = ("**B1-01 demo** ✔ commit abcdef1\n"
                "- 判：单测：`test_demo` 通过\n")
        doc.write_text(good)
        n, missing, errors = validate(doc, root, True)
        assert n == 1 and not missing and not errors, errors
        doc.write_text(good.replace(" ✔ commit abcdef1", ""))
        _, missing, errors = validate(doc, root, True)
        assert missing and errors, "missing marker must fail strict"
        doc.write_text(good.replace("`test_demo`", "`test_missing_xyz`"))
        _, _, errors = validate(doc, root, True)
        assert any("test_missing_xyz" in e for e in errors), errors
    print("card-receipt selftest PASS")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--doc", help="architecture plan markdown")
    ap.add_argument("--repo-root", default=".")
    ap.add_argument("--strict", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.selftest:
        selftest()
        return 0
    if not args.doc:
        ap.error("--doc is required")
    doc = pathlib.Path(args.doc)
    root = pathlib.Path(args.repo_root).resolve()
    n, missing, errors = validate(doc, root, args.strict)
    for e in errors:
        print(f"::error::{e}")
    print(f"cards={n} marked={n - len(missing)} missing={len(missing)} errors={len(errors)}")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
