#!/bin/bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
# ---------------------------------------------------------------------------
# L-8 故障注入：端口占用时 gateway_d 必须以非 0 退出且输出端口占用原因。
# ---------------------------------------------------------------------------
set -u
DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=./lib_tasks.sh
. "$DIR/lib_tasks.sh"

CASE=${1:?usage: case_bindfail.sh bindfail}
mkdir -p "$EV" "$LOGS"
need || { echo "ENV: 前置缺失（BIN/CLI/mock/python3/curl）"; exit 10; }
up || { echo "ENV: 守护栈未就绪（见 $LOGS）"; exit 10; }
trap 'down' EXIT

OUT="$LOGS/bindfail-second.log"
timeout 30 "$BIN/gateway_d" -h 127.0.0.1 -p "$GW_PORT" >"$OUT" 2>&1
rc=$?
ck "$([ "$rc" -ne 0 ] && [ "$rc" -ne 124 ] && echo 1 || echo 0)" \
    "bindfail: 端口占用时 gateway_d 立即非 0 退出（rc=$rc）"
ck "$(grep -qiE 'bind|address.*in use|EADDRINUSE' "$OUT" && echo 1 || echo 0)" \
    "bindfail: 日志包含端口占用原因"
summary
