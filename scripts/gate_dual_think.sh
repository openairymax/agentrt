#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# C-4 双思考 B 侧三值门禁：正文读取 + schema 校验 + 黄金集。
#   PASS=0 / FAIL=1 / SKIP=2（SKIP 不计 PASS）
# 用法：scripts/gate_dual_think.sh [--bin DIR]
#       scripts/gate_dual_think.sh selftest
set -uo pipefail

ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT/build/bin"
MODE="run"
while [ $# -gt 0 ]; do
    case "$1" in
        selftest) MODE="selftest"; shift ;;
        --bin) BIN="$2"; shift 2 ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

REVIEW_C="$ROOT/daemons/think_d/src/review/review_svc.c"
SCHEMA_C="$ROOT/daemons/think_d/src/service/review_schema.c"
TEST_C="$ROOT/daemons/think_d/tests/test_review_schema.c"
REVIEW_CALLER="$ROOT/daemons/agent_d/src/run/agent_review.c"
REVIEW_WIRE="$ROOT/daemons/agent_d/src/run/agent_run_exec_chain.c"
GOLDEN="$BIN/test_think_test_review_schema"

PASS=0
FAIL=0
SKIP=0

ok()  { echo "PASS  $1"; PASS=$((PASS + 1)); }
bad() { echo "FAIL  $1"; FAIL=$((FAIL + 1)); }
skip(){ echo "SKIP  $1"; SKIP=$((SKIP + 1)); }

has() { grep -Fq -- "$1" "$2" 2>/dev/null; }

# 反例注入（selftest）：复制五个真源文件到临时树，两段断言——锚点齐备但无
# 黄金集二进制时只报 SKIP（rc=2，门禁不以跳过放行）；破坏 L01 的锚点后必须
# rc=1 且点名 L01。复制真实文件而非桩内容：锚点随代码演进，桩会先于判据腐烂。
dual_think_selftest() {
    local sb rc out
    sb="$(mktemp -d "${TMPDIR:-/tmp}/airy-dualthink-st.XXXXXX")"
    trap 'rm -rf "$sb"' EXIT INT TERM
    for _f in "$REVIEW_C" "$SCHEMA_C" "$TEST_C" "$REVIEW_CALLER" "$REVIEW_WIRE"; do
        mkdir -p "$sb/$(dirname "${_f#"$ROOT"/}")"
        cp "$_f" "$sb/${_f#"$ROOT"/}"
    done
    mkdir -p "$sb/scripts" "$sb/bin"
    cp "$0" "$sb/scripts/gate_dual_think.sh"

    rc=0
    out="$(bash "$sb/scripts/gate_dual_think.sh" --bin "$sb/bin" 2>&1)" || rc=$?
    if [ "$rc" -ne 2 ]; then
        printf 'FAIL dual-think selftest 锚点齐备时应只报 SKIP（rc=%s）\n%s\n' "$rc" "$out" >&2
        exit 1
    fi

    : >"$sb/${REVIEW_C#"$ROOT"/}"
    rc=0
    out="$(bash "$sb/scripts/gate_dual_think.sh" --bin "$sb/bin" 2>&1)" || rc=$?
    if [ "$rc" -ne 1 ] || ! printf '%s\n' "$out" | grep -q 'FAIL  L01'; then
        printf 'FAIL dual-think selftest 破坏 L01 锚点后未判红（rc=%s）\n%s\n' "$rc" "$out" >&2
        exit 1
    fi
    printf 'PASS dual-think selftest 齐备=只 SKIP(rc=2)，破坏 L01=判红(rc=1)\n'
    exit 0
}

[ "$MODE" = "selftest" ] && dual_think_selftest

# L01 B 侧读正文：RPC 面透传 output_body，提示词把正文放在结构字段之前。
if has 'output_body' "$REVIEW_C" && has 'rv_prompt_t2' "$REVIEW_C" \
    && has 'rv_prompt_t1f' "$REVIEW_C"; then
    ok "L01 output_body 透传与提示词装配"
else
    bad "L01 output_body 透传与提示词装配"
fi

# L02 schema 严格校验：数值 0/1 + 非空 reason，缺省 fail。
if has 'cJSON_IsNumber' "$SCHEMA_C" && has 'reason' "$SCHEMA_C" \
    && has 'AIRY_REVIEW_SCHEMA' "$SCHEMA_C"; then
    ok "L02 schema 字段存在/类型/非空校验"
else
    bad "L02 schema 字段存在/类型/非空校验"
fi

# L03 分级策略缺省 fail：warn 仅作为显式回退。
if grep -Fq 'getenv("AIRY_REVIEW_SCHEMA")' "$SCHEMA_C" \
    && has 'rv_schema_mode' "$REVIEW_C"; then
    ok "L03 schema 分级 warn/fail（缺省 fail）"
else
    bad "L03 schema 分级 warn/fail（缺省 fail）"
fi

# L04 黄金集与负例存在。
if has '--break' "$TEST_C" && has 'expect_bad' "$TEST_C"; then
    ok "L04 黄金集负例与 --break 模式"
else
    bad "L04 黄金集负例与 --break 模式"
fi

# L05 黄金集真跑：固定输入 → 期望结构 + 关键断言全绿。
if [ ! -x "$GOLDEN" ]; then
    skip "L05 黄金集动态复跑（缺 ${GOLDEN}）"
elif "$GOLDEN" >/tmp/gate_dual_think.out 2>&1; then
    ok "L05 黄金集动态复跑（$(grep -o '[0-9]* checks, [0-9]* failures' /tmp/gate_dual_think.out | head -1))"
else
    bad "L05 黄金集动态复跑"
fi

# L06 故意破坏 schema 必判红：负例必须全部被拒。
if [ ! -x "$GOLDEN" ]; then
    skip "L06 破坏 schema 必判红（缺 ${GOLDEN}）"
elif "$GOLDEN" --break >/tmp/gate_dual_think_break.out 2>&1 \
    && grep -Fq 'broken-schema fixtures rejected' /tmp/gate_dual_think_break.out; then
    ok "L06 破坏 schema 必判红（$(grep -o '[0-9]* broken-schema' /tmp/gate_dual_think_break.out | head -1)）"
else
    bad "L06 破坏 schema 必判红"
fi

# L07 真机双思考链路：必须有真实生产调用证据（agent_d run_review → think.review）。
# 仅「服务面 + 黄金集」不算放行；缺少生产调用即 FAIL，不允许自认无调用而放行。
if [ -f "$REVIEW_CALLER" ] && has 'daemon_rpc_call' "$REVIEW_CALLER" \
    && has '"review"' "$REVIEW_CALLER" \
    && [ -f "$REVIEW_WIRE" ] && has 'agent_rev_apply' "$REVIEW_WIRE"; then
    ok "L07 真机双思考链路（生产调用证据：agent_d → think.review）"
else
    bad "L07 真机双思考链路（缺少生产调用证据，拒绝放行）"
fi

echo "SUMMARY dual-think: pass=$PASS fail=$FAIL skip=$SKIP"
if [ "$FAIL" -gt 0 ]; then
    exit 1
elif [ "$SKIP" -gt 0 ]; then
    echo "ERROR dual-think: $SKIP 项 SKIP，门禁不以跳过放行" >&2
    exit 2
elif [ "$PASS" -gt 0 ]; then
    exit 0
fi
exit 2
