#!/bin/bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
# BAN-151~BAN-180 全量零违规入口：不设基线、不允许差值豁免。
# 用法: ban-rule-check.sh [airymaxhub_root]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
if [ $# -ge 1 ]; then
    ROOT="$1"
else
    ROOT="$(cd "$SCRIPT_DIR/../../../../.." && pwd)"
fi

SCANNER="$SCRIPT_DIR/../../verify/security/forbidden_functions.sh"
if [ ! -f "$SCANNER" ]; then
    echo "ban-rule-check: forbidden_functions.sh missing" >&2
    exit 2
fi

out=$(bash "$SCANNER" "$ROOT" 2>&1) || {
    echo "$out" | tail -40
    echo "ban-rule-check FAIL"
    exit 1
}
if ! echo "$out" | grep -q 'Total issues: 0'; then
    echo "$out" | tail -40
    echo "ban-rule-check FAIL (unsummarized scanner output)"
    exit 1
fi
echo "$out" | tail -2
echo "ban-rule-check PASS"
