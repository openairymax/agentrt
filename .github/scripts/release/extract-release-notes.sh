#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# 抽取指定版本的公开发布正文（发布正文契约的唯一入口）。
#
# 用法：extract-release-notes.sh <version> [source] [out]
#   version 可带或不带 v 前缀（v0.1.21 / 0.1.21）
#   source  缺省为 tag：从 annotated tag v<version> 的注释正文读取；若 tag
#           注释未携带正文，则回退到 latest/manifest.stable.json 对应版本的
#           notes 字段（已发布版本兼容路径）。也可传一个已含 `## 概述`
#           的正文文件，或旧版 CHANGELOG.md 文件（保留兼容解析）。
#   未给 out 时输出到 stdout。
#
# 正文缺失或结构不满足以非零退出，避免发布链静默使用旧内容。

set -euo pipefail

ver="${1:-}"
source_ref="${2:-tag}"
out="${3:-}"

if [ -z "$ver" ]; then
    echo "usage: extract-release-notes.sh <version> [source] [out]" >&2
    exit 2
fi
ver="${ver#v}"

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

extract_from_changelog() {
    local file="$1" heading esc
    heading="$(grep -n -m1 -F "## [v${ver}]" "$file" | cut -d: -f1 || true)"
    if [ -z "$heading" ]; then
        esc="${ver//./\\.}"
        heading="$(grep -n -m1 -E "^## \[v${esc}-" "$file" | cut -d: -f1 || true)"
    fi
    if [ -z "$heading" ]; then
        echo "::error::旧版变更日志缺少 v${ver} 版本段" >&2
        return 1
    fi
    awk -v start="$heading" '
        NR < start { next }
        NR > start && /^## \[v/ { exit }
        /<!-- release-notes-begin -->/ { in_note = 1; next }
        /<!-- release-notes-end -->/ { in_note = 0; exit }
        in_note { print }
    ' "$file" > "$tmp"
}

if [ -f "$source_ref" ]; then
    if grep -q '^## 概述' "$source_ref"; then
        cp -f "$source_ref" "$tmp"
    else
        extract_from_changelog "$source_ref"
    fi
elif [ "$source_ref" = "tag" ] || [ -z "$source_ref" ]; then
    note=""
    if git rev-parse -q --verify "refs/tags/v${ver}" >/dev/null 2>&1; then
        note="$(git for-each-ref "refs/tags/v${ver}" --format='%(contents)')"
    fi
    if printf '%s\n' "$note" | grep -q '^## 概述'; then
        printf '%s\n' "$note" > "$tmp"
    else
        manifest="${AGENTRT_MANIFEST:-latest/manifest.stable.json}"
        if [ -f "$manifest" ] && command -v python3 >/dev/null 2>&1; then
            python3 - "$manifest" "v${ver}" > "$tmp" <<'PY'
import json
import sys

manifest, version = sys.argv[1], sys.argv[2]
data = json.load(open(manifest, encoding="utf-8"))
releases = data.get("releases", {})
entry = releases.get(version) or releases.get(version.lstrip("v")) or {}
sys.stdout.write(entry.get("notes", ""))
PY
        fi
    fi
else
    echo "::error::未知发布正文来源：$source_ref" >&2
    exit 1
fi

if ! grep -q '^## 概述' "$tmp"; then
    echo "::error::v${ver} 缺少发布正文：annotated tag 注释、manifest notes 或正文文件均不可用" >&2
    exit 1
fi

if [ -n "$out" ]; then
    mkdir -p "$(dirname "$out")"
    cp -f "$tmp" "$out"
    echo "发布正文已抽取：v${ver} -> ${out}"
else
    cat "$tmp"
fi
