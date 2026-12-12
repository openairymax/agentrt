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
# 用法：run-isolated-legs.sh <tag> [verdict-dir] [log-base]
#   tag        平台标签（linux / macos），进注解与日志名
#   verdict-dir  verdict 输出目录（缺省 $RUNNER_TEMP/airy-gate-a4）
#   log-base   日志前缀（缺省 ctest，保持既有取证步骤的文件名不变）
# 退出码：0 两腿与 verify 全过；1 有腿失败或隔离判红；2 用法错误。

set -u

TAG="${1:-}"
if [ -z "$TAG" ]; then
    printf '用法: %s <tag> [verdict-dir] [log-base]\n' "$0" >&2
    exit 2
fi
VDIR="${2:-${RUNNER_TEMP:-/tmp}/airy-gate-a4}"
BASE="${3:-ctest}"
GATE="scripts/gate_home_isolate.sh"
RUN=".github/scripts/run-ctest.sh"
mkdir -p "$VDIR" || exit 2

# 单腿：隔离跑 → 失败则一次性 rerun-failed → 仍失败才落盘判红标记。
# 标记文件是取证步骤的唯一依据（仅凭日志存在会把通过腿也开成 issue）。
run_leg() {
    leg="$1"
    shift
    log="/tmp/${BASE}.log"
    rlog="/tmp/${BASE}-rerun.log"
    if [ "$leg" = "tools" ]; then
        log="/tmp/${BASE}-tools.log"
        rlog="/tmp/${BASE}-tools-rerun.log"
    fi
    rc=0
    bash "$GATE" run --leg "$leg" --verdict-dir "$VDIR" -- \
        bash "$RUN" --tag "${TAG}-${leg}" --log "$log" "$@" || rc=$?
    if [ "$rc" -eq 0 ]; then
        return 0
    fi
    printf '::error::A-4 %s/%s 腿 FAILED rc=%s (attempt 1)，自动 rerun-failed…\n' \
        "$TAG" "$leg" "$rc"
    rc2=0
    bash "$RUN" --tag "${TAG}-${leg}" --rerun --log "$rlog" || rc2=$?
    if [ "$rc2" -eq 0 ]; then
        printf '::warning::A-4 %s/%s 腿 attempt1 失败但 rerun-failed 全过（flaky），用例层放行；隔离结论由 verify 终判\n' \
            "$TAG" "$leg"
        return 0
    fi
    : >"/tmp/${BASE}-${leg}.failed"
    return "$rc2"
}

rc=0
run_leg tests --exclude '^cli_' || rc=$?
run_leg tools --regex '^cli_' || rc=$?
bash "$GATE" verify --verdict-dir "$VDIR" || rc=$?
exit "$rc"
