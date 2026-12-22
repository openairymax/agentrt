#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# 从 CHANGELOG.md 抽取指定版本的公开发布正文（发布正文 SSoT）。
#
# 用法：extract-release-notes.sh <version> [changelog] [out]
#   version 可带或不带 v 前缀（v0.1.21 / 0.1.21）
#   未给 out 时输出到 stdout。
#
# 发布正文块以 `<!-- release-notes-begin -->` / `<!-- release-notes-end -->`
# 标记；缺版本段或缺发布正文块时以非零退出，避免发布链静默使用旧内容。

set -euo pipefail

ver="${1:-}"
changelog="${2:-CHANGELOG.md}"
out="${3:-}"

if [ -z "$ver" ]; then
    echo "usage: extract-release-notes.sh <version> [changelog] [out]" >&2
    exit 2
fi
ver="${ver#v}"

if [ ! -f "$changelog" ]; then
    echo "::error::未找到 CHANGELOG：$changelog" >&2
    exit 1
fi

heading="$(grep -n -m1 -F "## [v${ver}]" "$changelog" | cut -d: -f1 || true)"
if [ -z "$heading" ]; then
    esc="${ver//./\\.}"
    heading="$(grep -n -m1 -E "^## \[v${esc}-" "$changelog" | cut -d: -f1 || true)"
fi
if [ -z "$heading" ]; then
    echo "::error::CHANGELOG 缺少 v${ver} 版本段" >&2
    exit 1
fi

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

awk -v start="$heading" '
    NR < start { next }
    NR > start && /^## \[v/ { exit }
    /<!-- release-notes-begin -->/ { in_note = 1; next }
    /<!-- release-notes-end -->/ { in_note = 0; exit }
    in_note { print }
' "$changelog" > "$tmp"

if ! grep -q '^## 概述' "$tmp"; then
    echo "::error::CHANGELOG 的 v${ver} 段缺少发布正文块（release-notes-begin/end）" >&2
    exit 1
fi

if [ -n "$out" ]; then
    mkdir -p "$(dirname "$out")"
    cp -f "$tmp" "$out"
    echo "发布正文已抽取：v${ver} -> ${out}"
else
    cat "$tmp"
fi
