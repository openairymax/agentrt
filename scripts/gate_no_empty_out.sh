#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# 0 字节日志门禁（A-5 gate:runtime）：干净 AIRY_HOME 首启后，
# 整个 sandbox 内 `find -type f -size 0` 命中数必须为 0。
#
# 判据（run 子命令，两端同源）：
#   1. 静默 daemon 被真实派生（supervisor 日志有 spawn 行），
#      且不得留下 logs/<name>.out；
#   2. 有输出 daemon 的 .out 存在、非空、内容匹配；
#   3. sandbox 内 0 字节普通文件数为 0（白名单为空——出现即审计）。
#
# 夹具按平台分派（判据不变）：POSIX 用 /bin/sleep 与 /bin/echo；
# Windows 用 powershell.exe 的 Start-Sleep / Write-Output——原生 supervisor
# 只认盘符路径，给 /bin/* 测出来的红与判据无关。
#
# selftest 子命令是反例注入：同一场景加 AIRY_PREOPEN_OUT=1（旧预开行为），
# 必须检出静默 daemon 的 0 字节 .out；检不出说明门禁本身失效（fail-closed）。
#
# 用法：scripts/gate_no_empty_out.sh [run|selftest] [--bin <supervisor_d>] [--keep]

set -uo pipefail

ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="run"
BIN=""
KEEP=0
while [ $# -gt 0 ]; do
    case "$1" in
        run|selftest) MODE="$1"; shift ;;
        --bin) BIN="$2"; shift 2 ;;
        --keep) KEEP=1; shift ;;
        *) printf 'gate_no_empty_out: 未知参数 %s\n' "$1" >&2; exit 2 ;;
    esac
done

if [ -z "$BIN" ]; then
    for _c in "$ROOT/build/bin/supervisor_d" "$ROOT/bin/supervisor_d" \
              "$ROOT/build/daemons/supervisor_d/supervisor_d" \
              "$ROOT/build/bin/supervisor_d.exe" \
              "$ROOT/build/bin/Release/supervisor_d.exe" \
              "$ROOT/build/bin/Debug/supervisor_d.exe"; do
        [ -x "$_c" ] && BIN="$_c" && break
    done
fi
if [ ! -x "$BIN" ]; then
    printf 'SKIP gate:no-empty-out 缺 supervisor_d（--bin 指定构建产物）\n' >&2
    exit 2
fi

SB="$(mktemp -d "${TMPDIR:-/tmp}/airy-emptyout.XXXXXX")"
SUP_PID=""
cleanup() {
    # 早退路径也必须停掉 supervisor 及其子进程：忘记回收会让后台进程
    # 持有步骤的输出管道，Windows runner 上表现为步骤无限挂起。
    if [ -n "$SUP_PID" ]; then
        stop_sup >/dev/null 2>&1 || true
    fi
    if [ "$KEEP" = "1" ]; then
        printf 'gate_no_empty_out: 保留沙箱 %s\n' "$SB" >&2
    else
        rm -rf "$SB"
    fi
}
trap cleanup EXIT INT TERM

fail() {
    printf 'FAIL gate:no-empty-out %s\n' "$*" >&2
    # 判红必须自带现场：否则「门禁红了」与「夹具坏了」在日志里长得一样，
    # 复跑与定位都只能靠猜。supervisor 日志尾 + 沙箱实际落盘一起给出。
    if [ -f "$SB/sup.log" ]; then
        printf -- '--- supervisor log (tail 40) ---\n' >&2
        tail -n 40 "$SB/sup.log" >&2 || true
    fi
    printf -- '--- files under sandbox (bytes path) ---\n' >&2
    find "$SB" -type f -exec wc -c {} + 2>/dev/null | sed 's/^/  /' >&2 || true
    exit 1
}
ok() { printf 'PASS gate:no-empty-out %s\n' "$*"; }

HOME_DIR="$SB/home"
mkdir -p "$HOME_DIR/bin" "$HOME_DIR/config" "$HOME_DIR/run" "$HOME_DIR/logs"

# 夹具平台分派：判据（静默者不留文件 / 出声者非空 / 全树 0 字节数为 0）
# 两端同源，差异只在「谁来当 daemon」。Windows 上 supervisor_d 是原生进程，
# 只认盘符路径与 .exe：给 /bin/sleep 等于给它一个不存在的路径，测出来的红
# 与判据无关。故两端各取本平台的静默/出声夹具，并统一把 AIRY_HOME 转成
# 原生路径（bash 侧仍用 POSIX 形态读同一棵树）。
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) GATE_WIN=1 ;;
    *) GATE_WIN=0 ;;
esac

if [ "$GATE_WIN" = "1" ]; then
    AIRY_HOME_NATIVE="$(cygpath -w "$HOME_DIR")"
    RUNTIME_NATIVE="$(cygpath -w "$SB/run")"
    PS_BIN="$(command -v powershell.exe || printf '/c/Windows/System32/WindowsPowerShell/v1.0/powershell.exe')"
    PS_NATIVE="$(cygpath -w "$PS_BIN")"
    SILENT_BIN="$PS_NATIVE"
    SILENT_ARGS='-NoProfile -NonInteractive -Command "Start-Sleep -Seconds 30"'
    ECHO_BIN="$PS_NATIVE"
    ECHO_ARGS='-NoProfile -NonInteractive -Command "Write-Output gate-output"'
else
    AIRY_HOME_NATIVE="$HOME_DIR"
    RUNTIME_NATIVE="$SB/run"
    SILENT_BIN=/bin/sleep
    SILENT_ARGS=30
    ECHO_BIN=/bin/echo
    ECHO_ARGS=gate-output
fi

# 声明：静默者留活口（30s），出声者写一行即退（CORE 退避复活无碍）。
# 值里可能含空格与引号（Windows 的 powershell 命令行），一律按原文写入，
# 由 supervisor 侧按「bin 整体加引号 + args 原样拼接」消费。
{
    printf 'AIRY_PROFILE=gate\n'
    printf 'AIRYRT_LAUNCH_CORE="gate_silent_d gate_echo_d"\n'
    printf 'AIRYRT_LAUNCH_BIN_gate_silent_d=%s\n' "$SILENT_BIN"
    printf 'AIRYRT_LAUNCH_ARGS_gate_silent_d=%s\n' "$SILENT_ARGS"
    printf 'AIRYRT_LAUNCH_BIN_gate_echo_d=%s\n' "$ECHO_BIN"
    printf 'AIRYRT_LAUNCH_ARGS_gate_echo_d=%s\n' "$ECHO_ARGS"
} >"$HOME_DIR/config/profile.env"

export AIRY_HOME="$AIRY_HOME_NATIVE"
export AIRY_RUNTIME_DIR="$RUNTIME_NATIVE"
export AIRYRT_SUP_TICK_MS=200
export AIRYRT_SUP_BACKOFF_BASE_MS=200
export AIRYRT_ADMIT_CMD="/nonexistent/airy-rt-cap"
if [ "$MODE" = "selftest" ]; then
    export AIRY_PREOPEN_OUT=1
else
    unset AIRY_PREOPEN_OUT
fi

"$BIN" >"$SB/sup.log" 2>&1 &
SUP_PID=$!

wait_for() { # wait_for <描述> <秒> <命令...>
    _wf_desc="$1"
    _wf_secs="$2"
    shift 2
    _wf_i=0
    while [ "$_wf_i" -lt $((_wf_secs * 20)) ]; do
        "$@" >/dev/null 2>&1 && return 0
        kill -0 "$SUP_PID" 2>/dev/null || return 1
        sleep 0.05
        _wf_i=$((_wf_i + 1))
    done
    printf 'gate_no_empty_out: 等待超时: %s\n' "$_wf_desc" >&2
    return 1
}

has_spawn() { grep -q "spawn $1 pid=" "$SB/sup.log"; }
echo_ready() {
    [ -s "$HOME_DIR/logs/gate_echo_d.out" ] &&
        grep -q 'gate-output' "$HOME_DIR/logs/gate_echo_d.out"
}
silent_file() { [ -e "$HOME_DIR/logs/gate_silent_d.out" ]; }

# 判活须区分僵尸：已退出但未 wait 的子进程 kill -0 仍成功，若据此认为
# 「还活着」会把正常路径也拖满宽限。ps stat 以 Z 开头视为已退出；ps
# 不支持该形态时保守按存活处理（仅多等一个宽限，不影响判据）。
sup_alive() {
    kill -0 "$SUP_PID" 2>/dev/null || return 1
    _sa_st="$(ps -o stat= -p "$SUP_PID" 2>/dev/null | tr -d ' ' || true)"
    case "$_sa_st" in
        Z*) return 1 ;;
        *) return 0 ;;
    esac
}

# 收尾必须有界：2026-12-16 run 49716351854 的 windows-build 在 Gate A-5
# 步骤停留 44 分钟后被中止（job 153148908100 step 11），原 `wait` 无上限，
# supervisor 不应答 TERM 就会占满整个 job 超时。改为 TERM → 5s 宽限 →
# KILL → 5s 观察，绝不无界等待。
stop_sup() {
    # Windows 原生进程必须先按 WinPID 结束整棵进程树：MSYS 的 kill 只
    # 命中壳层进程，残留 powershell 子进程仍持有输出管道，CI 步骤会
    # 一直等到 job 超时。
    if [ "$GATE_WIN" = "1" ] && [ -r "/proc/$SUP_PID/winpid" ]; then
        _wp="$(cat "/proc/$SUP_PID/winpid" 2>/dev/null || true)"
        if [ -n "$_wp" ]; then
            taskkill //F //T //PID "$_wp" >/dev/null 2>&1 || true
        fi
    fi
    kill -TERM "$SUP_PID" 2>/dev/null || true
    _ss=0
    while [ "$_ss" -lt 50 ] && sup_alive; do
        sleep 0.1
        _ss=$((_ss + 1))
    done
    if sup_alive; then
        printf 'gate_no_empty_out: supervisor 未在 5s 内响应 TERM，改 KILL\n' >&2
        kill -KILL "$SUP_PID" 2>/dev/null || true
        _ss=0
        while [ "$_ss" -lt 50 ] && sup_alive; do
            sleep 0.1
            _ss=$((_ss + 1))
        done
        if sup_alive; then
            printf 'gate_no_empty_out: supervisor 仍未退出（pid %s），继续清理\n' \
                "$SUP_PID" >&2
            return 0
        fi
    fi
    if [ "$GATE_WIN" != "1" ]; then
        wait "$SUP_PID" 2>/dev/null || true
    fi
    SUP_PID=""
}

# 等待预算 20s：夹具是真实进程（Windows 上还要起 powershell 宿主），
# 冷启动在负载高的 runner 上远超 1s；预算只是上限，命中即走，不拖正常路径。
wait_for "supervisor 派生 gate_silent_d" 20 has_spawn gate_silent_d ||
    fail "静默 daemon 未被派生（无法证明判据有效）"
wait_for "gate_echo_d 输出落盘" 20 echo_ready ||
    fail "有输出 daemon 的 .out 未在 20s 内出现非空内容"

stop_sup

if [ "$MODE" = "selftest" ]; then
    # 反例：旧预开行为下静默 daemon 必须留下 0 字节 .out
    silent_file || fail "反例未被检出：AIRY_PREOPEN_OUT=1 下也无 .out（门禁判据失效）"
    [ -s "$HOME_DIR/logs/gate_silent_d.out" ] &&
        fail "反例 .out 非空（预期 0 字节）"
    ok "selftest 反例已判红（预开 .out=0 字节可检出）"
    exit 0
fi

silent_file && fail "静默 daemon 留下 logs/gate_silent_d.out（应为不存在）"
grep -q 'gate-output' "$HOME_DIR/logs/gate_echo_d.out" ||
    fail "有输出 daemon 的 .out 内容不符"

EMPTY_LIST="$(find "$HOME_DIR" -type f -size 0 -print 2>/dev/null)"
if [ -n "$EMPTY_LIST" ]; then
    printf '%s\n' "$EMPTY_LIST" | sed 's/^/  /' >&2
    fail "干净 AIRY_HOME 内仍有 0 字节文件（白名单为空）"
fi

ok "silent=无文件 echo=非空 empty=0"
