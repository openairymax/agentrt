#!/bin/bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
# 将 AirymaxRT 自持的 CI/git 脚本树同步到已物化的 tools 目录兼容位。
# 物理真源固定在本仓 .github/scripts/{ci,git}；tools 侧仅保留 ops/airy_depgraph
# 等产品资产。兼容位维持既有 PROJECT_ROOT/tools/scripts/ci 路径契约，避免门禁
# 与发布脚本的根路径解析分叉。
#
# 用法: sync-ci-tools.sh <tools-root> [ci-scripts-source-dir]
# 退出: 0 成功 / 2 参数或源文件缺失（fail-closed）
set -euo pipefail
export LC_ALL=C

target="${1:-}"
src="${2:-$(cd "$(dirname "$0")" && pwd)}"
[ -n "$target" ] && [ -d "$target" ] || {
    echo "sync-ci-tools: tools root not found: ${target:-<empty>}" >&2
    exit 2
}
for sub in ci git; do
    [ -d "$src/$sub" ] || {
        echo "sync-ci-tools: missing source: $src/$sub" >&2
        exit 2
    }
done
required=(
    "$src/ci/quality/gates/quality-gate.sh"
    "$src/ci/quality/gates/standards-policy-check.py"
    "$src/ci/quality/standards-coverage-check.py"
    "$src/ci/quality/standards-to-gates.yml"
    "$src/ci/quality/standards-policy-baseline.json"
    "$src/git/commit-rules.sh"
    "$src/git/commit-msg"
)
for f in "${required[@]}"; do
    [ -f "$f" ] || {
        echo "sync-ci-tools: missing required CI file: $f" >&2
        exit 2
    }
done
mkdir -p "$target/scripts"
rm -rf "$target/scripts/ci" "$target/scripts/git"
cp -a "$src/ci" "$target/scripts/ci"
cp -a "$src/git" "$target/scripts/git"
for rel in ci/quality/gates/quality-gate.sh ci/quality/standards-coverage-check.py \
           ci/quality/standards-to-gates.yml git/commit-rules.sh; do
    [ -f "$target/scripts/$rel" ] || {
        echo "sync-ci-tools: copy verification failed: $rel" >&2
        exit 2
    }
done
echo "sync-ci-tools: synced .github/scripts/{ci,git} -> $target/scripts"
