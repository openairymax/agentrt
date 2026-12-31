#!/bin/bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
# C11 _Static_assert 硬约束：全量扫描空断言，零容忍、无基线差值。
# 用法: static-assert-check.sh [agentrt_root]
set -euo pipefail

if [ $# -ge 1 ]; then
    ROOT="$1"
else
    SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
    ROOT="$(cd "$SCRIPT_DIR/../../../../.." && pwd)/agent-workload/agentrt"
fi

if [ ! -d "$ROOT" ]; then
    echo "static-assert-check: root missing: $ROOT" >&2
    exit 2
fi

hits=$(grep -rnE '(^|[^A-Za-z0-9_])(_?[A-Za-z_]*static_assert|assert)[[:space:]]*\([[:space:]]*(1|true)[[:space:]]*[,)]' \
    "$ROOT" --include='*.c' --include='*.h' 2>/dev/null | grep -v '/\.git/' || true)

if [ -n "$hits" ]; then
    echo "empty/static assertion violations:" >&2
    echo "$hits" >&2
    exit 1
fi
echo "static-assert-check PASS (zero trivial assertions)"
