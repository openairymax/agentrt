#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# A-4 测试隔离的跨平台腿入口（§17.1 A-4 判据面）
#
# 为什么是脚本而不是 workflow 内联：隔离判据此前只内联在 linux 腿里，macOS
# 腿只跑裸 ctest——「测试不得写真实 $HOME」这条承诺于是只在三分之一的平台上
# 被验证，而台账仍把它记成全局已交付。把两腿的执行与放行规则收进这里，各平台
# 跑同一份实现，避免每腿各写一份后慢慢漂移（判据漂移 = 门禁失效且无人发现）。
#
# 两腿按用例名前缀切分（与 gate_home_isolate.sh 的 verdict 契约一致）：
#   tests 腿：--exclude '^cli_'   tools 腿：--regex '^cli_'
# 缺一腿时 verify 判红，避免「只跑一条腿也算通过」。
#
# flaky 放行与隔离判据的次序（一次修正）：重试曾经在 gate 之外做——首轮判红
# 后绕开快照直接 rerun-failed，rerun 通过就放行，而 verdict 里留着首轮的 FAIL，
# 于是「用例已放行」与「verify 判红」互相打架；反过来若让 rerun 覆盖 verdict，
# 首轮写进真实 $HOME 的污染就被洗白。两种错都是把两件独立的事压进一个返回值。
# 现在把重试整体搬进 gate 的沙箱内：快照窗口覆盖首轮与 rerun 两次执行，
# 用例层 flaky 仍一次性放行，HOME 污染则无论哪一轮发生都判红——放行规则与
# 判据不再互斥。
#
# 用法：
#   run-isolated-legs.sh <tag> [verdict-dir] [log-base]
#   run-isolated-legs.sh leg <leg> <tag> <log-base> [ctest 追加参数...]
# 第一条是外部入口（两腿 + verify 终判）；第二条由 gate 以 `run -- ...` 调用，
# 不再对外。
# 退出码：0 两腿与 verify 全过；1 有腿失败或隔离判红；2 用法错误。

set -u

GATE="scripts/gate_home_isolate.sh"
RUN=".github/scripts/pipeline/run-ctest.sh"
SELF=$(cd "$(dirname "$0")" && pwd)/$(basename "$0")

# 日志名沿用既有取证步骤的约定（Dump ctest logs 按 tests/tools 分文件读）。
leg_logs() {
    LOG="/tmp/${BASE}.log"
    RLOG="/tmp/${BASE}-rerun.log"
    if [ "$1" = "tools" ]; then
        LOG="/tmp/${BASE}-tools.log"
        RLOG="/tmp/${BASE}-tools-rerun.log"
    fi
}

# 沙箱内跑一腿：首轮失败就 rerun-failed 一次，仍失败才判红。
# 由 gate 调用，故两次执行共享同一快照窗口——污染不会被重试掩盖。
leg_body() {
    local leg="$1" rc=0 rc2=0
    shift
    leg_logs "$leg"
    bash "$RUN" --tag "${TAG}-${leg}" --log "$LOG" "$@" || rc=$?
    if [ "$rc" -eq 0 ]; then
        return 0
    fi
    printf '::warning::A-4 %s/%s 腿首轮失败 rc=%s，沙箱内 rerun-failed（隔离判据不因重试放宽）\n' \
        "$TAG" "$leg" "$rc"
    bash "$RUN" --tag "${TAG}-${leg}" --rerun --log "$RLOG" || rc2=$?
    return "$rc2"
}

# 外部入口：一腿一次 gate 调用（verdict 由 gate 唯一写入，避免两处各写一份）。
run_leg() {
    local leg="$1" rc=0
    shift
    leg_logs "$leg"
    bash "$GATE" run --leg "$leg" --verdict-dir "$VDIR" -- \
        bash "$SELF" leg "$leg" "$TAG" "$BASE" "$@" || rc=$?
    if [ "$rc" -ne 0 ]; then
        # 标记是取证步骤的唯一依据：仅对判红腿开 ci-debug 单，通过腿只留 artifact。
        : >"/tmp/${BASE}-${leg}.failed"
        return "$rc"
    fi
    return 0
}

if [ "${1:-}" = "leg" ]; then
    [ $# -ge 4 ] || { printf '用法: %s leg <leg> <tag> <log-base> [args...]\n' "$0" >&2; exit 2; }
    LEG="$2"
    TAG="$3"
    BASE="$4"
    shift 4
    leg_body "$LEG" "$@"
    exit $?
fi

TAG="${1:-}"
if [ -z "$TAG" ]; then
    printf '用法: %s <tag> [verdict-dir] [log-base]\n' "$0" >&2
    exit 2
fi
VDIR="${2:-${RUNNER_TEMP:-/tmp}/airy-gate-a4}"
BASE="${3:-ctest}"
mkdir -p "$VDIR" || exit 2

rc=0
run_leg tests --exclude '^cli_' || rc=$?
run_leg tools --regex '^cli_' || rc=$?
bash "$GATE" verify --verdict-dir "$VDIR" || rc=$?
exit "$rc"
