#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# 用例注册面契约（跨平台）
#
# 为什么需要：`ctest -N` 的条数相等，不代表注册的是同一批用例。Windows 腿
# 比 POSIX 腿少 188 例（daemons 整树按 P25 不注册 + 多处 UNIX 守卫），这个
# 结论此前只能靠人工读 CMake；改名、漏注册、误删都不会产生任何红因。
# 本闸门把「注册面」变成可核对的集合关系：
#   1) 同一契约的用例在三端应同名；实现确需分平台的，用变体声明显式登记
#      （canonical platform actual），登记后按 canonical 参与比对；
#   2) linux 与 macos 的名称集合必须完全相同（POSIX 面同源）；
#   3) windows 集合必须落在 linux 集合内，例外只允许名单内的 Windows
#      专属语义用例（进程 wait 的 argv 传递一类）；
#   4) 名单条目必须在 windows 清单里真实存在——用例改名或删除后名单残留
#      即判红，避免「名单继续放行一个早已不存在的名字」；
#   5) 变体条目的 actual 必须在声明平台清单里真实存在，否则同样是残留。
# 只判集合，不判顺序、耗时与用例内容。
#
# 用法: check-test-parity.sh <inv-dir> [allowlist] [variants]
#   <inv-dir> 下按 artifact 名分子目录：ctest-inventory-{linux,macos,windows}
# 退出: 0 通过 / 1 违例 / 2 用法或输入缺失
set -uo pipefail

# 集合判据必须与 runner 的 locale 无关：sort 的排序与 comm 的合并都走
# strcoll，缺 locale 的镜像上会退化成不一致的顺序（本地实证：en_US.UTF-8
# 缺失时 sort -c 报 disorder），同一份清单因此在两台机器上得到不同结论。
export LC_ALL=C

DIR=${1:-}
ALLOW=${2:-}
VARIANT=${3:-}
WORK=$(mktemp -d) || exit 2
trap 'rm -rf "$WORK"' EXIT

die() {
    printf '::error::%s\n' "$*"
    exit 1
}

# 清单是 `ctest -N` 的原始输出，只取用例名：不同 ctest 版本的排版差异
# （列宽、`Test #1:` 与 `Test #  1:`）都收敛在同一个正则里。
names_of() {
    local d=$1 out=$2
    [ -d "$d" ] || die "缺少注册面 artifact：$d"
    cat "$d"/*.inventory 2>/dev/null \
        | sed -n 's/^[[:space:]]*Test[[:space:]]*#[0-9][0-9]*:[[:space:]]*\([^[:space:]]\{1,\}\).*/\1/p' \
        | sort -u >"$out"
    [ -s "$out" ] || die "注册面清单为空：$d"
}

# 变体声明按平台拆表：canonical<TAB>platform<TAB>actual -> platform 表内
# 只留 actual<TAB>canonical，供 awk 一次性替换。
load_variants() {
    : >"$WORK/variants.all"
    if [ -n "$VARIANT" ] && [ -f "$VARIANT" ]; then
        grep -vE '^[[:space:]]*(#|$)' "$VARIANT" \
            | awk 'NF>=3{print $2"\t"$3"\t"$1}' >"$WORK/variants.all"
    fi
    for p in linux macos windows; do
        awk -F'\t' -v p="$p" '$1==p{print $2"\t"$3}' \
            "$WORK/variants.all" >"$WORK/variants-$p"
    done
}

# 残留判据：声明了某平台用某个名字，该名字就必须真在该平台注册表中。
check_variants() {
    local p a canon
    while IFS=$'\t' read -r p a canon; do
        [ -n "$p" ] || continue
        grep -qxF "$a" "$WORK/raw-$p" || die "变体条目不在 ${p} 清单内：${a}（canonical ${canon}）"
    done <"$WORK/variants.all"
}

# 归一化：平台专属名换成 canonical；未声明的名字原样保留。
apply_variants() {
    local p=$1
    if [ -s "$WORK/variants-$p" ]; then
        awk -F'\t' 'NR==FNR{m[$1]=$2;next}{print ($0 in m)?m[$0]:$0}' \
            "$WORK/variants-$p" "$WORK/raw-$p" | sort -u >"$WORK/$p"
    else
        cp "$WORK/raw-$p" "$WORK/$p"
    fi
}

# 判据自证：六种输入必须分别得到 0/1/1/1/0/1。闸门本身写歪（正则不吃
# CRLF、名单比较反向、变体替换方向反了）时，真实运行仍会给出一个结论，
# 只有反例能把它暴露出来。
expect() {
    local want=$1
    shift
    bash "$0" "$@" >/dev/null 2>&1
    local got=$?
    if [ "$got" -ne "$want" ]; then
        printf '::error::selftest: 期望退出 %s，实得 %s（%s）\n' "$want" "$got" "$*"
        return 1
    fi
}

self_test() {
    local root="${WORK}/fx"
    local allow="${WORK}/allow.txt"
    local var="${WORK}/variants.txt"
    local posix="Test project /b
  Test  #1: a_test
  Test  #2: b_test"
    mkdir -p "${root}"/ctest-inventory-{linux,macos,windows}
    printf '%s\n' "$posix" >"${root}/ctest-inventory-linux/ctest.log.inventory"
    printf '%s\n' "$posix" >"${root}/ctest-inventory-macos/ctest.log.inventory"
    printf 'Test project C:\\b\r\n  Test #1: a_test\r\n  Test #2: b_test\r\n' \
        >"${root}/ctest-inventory-windows/ctest.log.inventory"
    : >"$allow"
    : >"$var"
    expect 0 "${root}" "$allow" "$var" || return 1
    printf '  Test  #3: c_test\n' >>"${root}/ctest-inventory-linux/ctest.log.inventory"
    expect 1 "${root}" "$allow" "$var" || return 1
    cp "${root}/ctest-inventory-macos/ctest.log.inventory" \
        "${root}/ctest-inventory-linux/ctest.log.inventory"
    printf 'Test project C:\\b\r\n  Test #1: a_test\r\n  Test #2: b_test\r\n  Test #3: stray_test\r\n' \
        >"${root}/ctest-inventory-windows/ctest.log.inventory"
    : >"$allow"
    expect 1 "${root}" "$allow" "$var" || return 1
    printf 'Test project C:\\b\r\n  Test #1: a_test\r\n  Test #2: b_test\r\n' \
        >"${root}/ctest-inventory-windows/ctest.log.inventory"
    printf 'ghost_test\n' >"$allow"
    expect 1 "${root}" "$allow" "$var" || return 1
    # 变体：macOS 侧改名，登记后必须放行
    : >"$allow"
    printf 'Test project /b\n  Test  #1: a_test\n  Test  #2: b_test_mac\n' \
        >"${root}/ctest-inventory-macos/ctest.log.inventory"
    printf 'b_test macos b_test_mac\n' >"$var"
    expect 0 "${root}" "$allow" "$var" || return 1
    # 变体残留：声明 macos 用 b_gone，清单里没有 -> 必须判红
    printf 'b_gone macos b_gone\n' >"$var"
    expect 1 "${root}" "$allow" "$var" || return 1
    printf 'SELFTEST PASS: 集合契约六例（同集/漂移/越界/名单/变体/变体残留）\n'
}

case "${1:-}" in
--selftest)
    self_test || exit 1
    exit 0
    ;;
esac

[ -n "$DIR" ] && [ -d "$DIR" ] || {
    printf '::error::用法: %s <inv-dir> [allowlist] [variants]\n' "$0"
    exit 2
}

names_of "$DIR/ctest-inventory-linux" "$WORK/raw-linux"
names_of "$DIR/ctest-inventory-macos" "$WORK/raw-macos"
names_of "$DIR/ctest-inventory-windows" "$WORK/raw-windows"

load_variants
check_variants
apply_variants linux
apply_variants macos
apply_variants windows

# POSIX 两腿必须逐名同集：少一例就是某平台漏注册，多一例就是守卫写歪。
if ! cmp -s "$WORK/linux" "$WORK/macos"; then
    printf '::error::POSIX 注册面不一致（linux vs macos，变体归一化后）\n'
    diff -u "$WORK/linux" "$WORK/macos" | sed -n '1,60p' | sed 's/^/::error::  /'
    exit 1
fi

if [ -n "$ALLOW" ] && [ -f "$ALLOW" ]; then
    grep -vE '^[[:space:]]*(#|$)' "$ALLOW" | sed 's/[[:space:]]*$//' | sort -u >"$WORK/allow"
else
    : >"$WORK/allow"
fi

comm -13 "$WORK/linux" "$WORK/windows" >"$WORK/win_only"
comm -23 "$WORK/win_only" "$WORK/allow" >"$WORK/unexpected"
if [ -s "$WORK/unexpected" ]; then
    printf '::error::windows 注册了 POSIX 面没有、且不在名单内的用例：\n'
    sed 's/^/::error::  /' "$WORK/unexpected"
    exit 1
fi

comm -13 "$WORK/windows" "$WORK/allow" >"$WORK/stale"
if [ -s "$WORK/stale" ]; then
    printf '::error::名单条目不在 windows 清单内（已改名或删除，需同步名单）：\n'
    sed 's/^/::error::  /' "$WORK/stale"
    exit 1
fi

L=$(wc -l <"$WORK/linux")
M=$(wc -l <"$WORK/macos")
W=$(wc -l <"$WORK/windows")
X=$(wc -l <"$WORK/win_only")
V=$(grep -c . "$WORK/variants.all" 2>/dev/null || true)
V=${V:-0}
P=$((L - W + X))
printf 'PARITY PASS: linux %s / macos %s / windows %s；windows 专属 %s；POSIX 独有 %s；变体 %s（P25 与 UNIX 守卫）\n' \
    "$L" "$M" "$W" "$X" "$P" "$V"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
        printf '### 用例注册面契约\n\n'
        printf '| 平台 | 注册用例 | 说明 |\n|---|---|---|\n'
        printf '| linux | %s | POSIX 面基准 |\n' "$L"
        printf '| macos | %s | 与 linux 逐名同集（变体归一化后） |\n' "$M"
        printf '| windows | %s | POSIX 独有 %s 例不注册 |\n' "$W" "$P"
        printf '\nwindows 专属（名单内）：%s 例；平台变体声明：%s 条\n' "$X" "$V"
    } >>"$GITHUB_STEP_SUMMARY"
fi
