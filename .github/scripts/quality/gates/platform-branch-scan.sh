#!/bin/bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
# 平台分支三态台账（info gate）：实现 / 显式 ENOSYS / 空，输出 JSON。
# 用法: platform-branch-scan.sh [--out <json>] [--selftest]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../../../../.." && pwd)"
AGENTRT="${AIRY_AGENTRT_ROOT:-${PROJECT_ROOT}/agent-workload/agentrt}"
PRODUCTS="${AIRY_PRODUCTS_ROOT:-${PROJECT_ROOT}/agent-workload/products}"
OUT="${AIRY_PLATFORM_LEDGER:-/tmp/platform-branch-ledger.json}"

while [ $# -gt 0 ]; do
    case "$1" in
        --out) OUT="${2:?--out 需要路径}"; shift 2 ;;
        --selftest) python3 "$SCRIPT_DIR/platform-branch-scan.py" --selftest; exit $? ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ ! -d "$AGENTRT" ] || [ ! -d "$PRODUCTS" ]; then
    echo "platform-branch-scan: source tree missing (agentrt=$AGENTRT products=$PRODUCTS)" >&2
    exit 2
fi
python3 "$SCRIPT_DIR/platform-branch-scan.py" --agentrt "$AGENTRT" --products "$PRODUCTS" --out "$OUT"
