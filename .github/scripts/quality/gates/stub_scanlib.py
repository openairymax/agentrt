# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""G6 语义桩与平台分支扫描共享库（函数解析/分类）。"""

import re

FUNC_RE = re.compile(
    r"(?m)^[A-Za-z_][A-Za-z0-9_\s\*]*?\b([A-Za-z_]\w*)\s*\(([^;{}]*)\)\s*\{")
CAST_RE = re.compile(r"\(void\)\s*[A-Za-z_]\w*\s*;")
SUCCESS_RE = re.compile(
    r"return\s+(?:0|AIRY_EOK|AIRY_OK|CHANNEL_OK|true)\s*;")
REJECT_RE = re.compile(
    r"return\s+(?:AIRY_ENOSYS|ENOSYS|AIRY_ERR_NOT_SUPPORTED|AIRY_ENOTSUP|ENOTSUP)\s*;")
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


def iter_functions(clean):
    for m in FUNC_RE.finditer(clean):
        name = m.group(1)
        if name in KEYWORDS:
            continue
        open_pos = clean.find("{", m.end() - 1)
        close_pos = match_brace(clean, open_pos)
        line = clean.count("\n", 0, m.start()) + 1
        yield name, m.start(), open_pos, close_pos, line


def classify_body(body):
    slim = CAST_RE.sub("", body).strip()
    if slim == "" or SUCCESS_RE.fullmatch(slim):
        return "empty"
    if REJECT_RE.fullmatch(slim):
        return "explicit-enosys"
    return "implemented"
