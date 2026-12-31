#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
# 密钥/凭据扫描（B0-03）：PR/推送区间增量硬阻断，全历史带只降不升审计基线。
# 用法: secret-scan.sh [--range A..B|--full|--tree|--auto] [--repo DIR] [--selftest]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG="${HERE}/gitleaks.toml"
BASELINE="${HERE}/secret-scan-baseline.json"
SELF="${HERE}/$(basename "${BASH_SOURCE[0]}")"
GITLEAKS="${GITLEAKS_BIN:-gitleaks}"
MODE="auto"
RANGE=""
REPO="."

while [ $# -gt 0 ]; do
    case "$1" in
        --range) MODE="range"; RANGE="${2:?--range needs A..B}"; shift 2 ;;
        --full) MODE="full"; shift ;;
        --tree) MODE="tree"; shift ;;
        --repo) REPO="${2:?--repo needs a directory}"; shift 2 ;;
        --selftest) MODE="selftest"; shift ;;
        -h|--help) sed -n '2,6p' "$0"; exit 0 ;;
        *) echo "secret-scan: unknown argument: $1" >&2; exit 2 ;;
    esac
done

if ! command -v "$GITLEAKS" >/dev/null 2>&1; then
    echo "secret-scan: 缺少必需工具: gitleaks" >&2
    exit 2
fi
for f in "$CONFIG" "$BASELINE"; do
    if [ ! -f "$f" ]; then
        echo "secret-scan: 缺少配置或基线: $f" >&2
        exit 2
    fi
done

scan() {
    local rc=0
    set +e
    case "$1" in
        range)
            "$GITLEAKS" git --redact --no-banner --no-color -c "$CONFIG" \
                --exit-code 1 --log-opts="$2" . ;;
        full)
            "$GITLEAKS" git --redact --no-banner --no-color -c "$CONFIG" \
                -b "$BASELINE" --exit-code 1 --timeout 180 . ;;
        tree)
            "$GITLEAKS" dir --redact --no-banner --no-color -c "$CONFIG" --exit-code 1 . ;;
    esac
    rc=$?
    set -e
    return "$rc"
}

if [ "$MODE" = "selftest" ]; then
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    git init -q "$tmp"
    git -C "$tmp" config user.email selftest@example.invalid
    git -C "$tmp" config user.name selftest
    mkdir -p "$tmp/tests/fixtures" "$tmp/src"
    printf 'aws_access_key_id = AKIAABCDEFGHIJKLMNOP\n' >"$tmp/tests/fixtures/fake.txt"  # gitleaks:allow
    git -C "$tmp" add .
    git -C "$tmp" commit -qm fixture
    if ! GITLEAKS_BIN="$GITLEAKS" bash "$SELF" --tree --repo "$tmp" >/dev/null 2>&1; then
        echo "secret-scan selftest FAIL: tests/fixtures false positive" >&2
        exit 1
    fi
    printf 'aws_access_key_id = AKIAABCDEFGHIJKLMNOP\n' >"$tmp/src/leak.txt"  # gitleaks:allow
    git -C "$tmp" add .
    git -C "$tmp" commit -qm leak
    rc=0
    GITLEAKS_BIN="$GITLEAKS" bash "$SELF" --range HEAD~1..HEAD --repo "$tmp" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 1 ]; then
        echo "secret-scan selftest FAIL: injected AKIA not blocked (rc=$rc)" >&2
        exit 1
    fi
    echo "secret-scan selftest PASS: fixture allowed, AKIA leak blocked"
    exit 0
fi

if [ ! -d "$REPO" ]; then
    echo "secret-scan: 仓库目录不存在: $REPO" >&2
    exit 2
fi
if [ "$MODE" = "auto" ]; then
    base="${AIRY_SECRET_BASE:-${AIRY_COMMIT_BASE:-}}"
    case "$base" in
        ''|0000000000000000000000000000000000000000) MODE="tree" ;;
        *) MODE="range"; RANGE="${base}..HEAD" ;;
    esac
fi
cd "$REPO"
rc=0
scan "$MODE" "$RANGE" || rc=$?
case "$rc" in
    0) echo "secret-scan: PASS (${MODE})"; exit 0 ;;
    1) echo "secret-scan: FAIL (${MODE}) credentials or secrets detected" >&2; exit 1 ;;
    *) echo "secret-scan: ERROR (${MODE}) gitleaks rc=${rc}" >&2; exit 2 ;;
esac
