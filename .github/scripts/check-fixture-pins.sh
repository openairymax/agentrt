#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# check-fixture-pins.sh — 断言 lf-gate-fixture 的兄弟仓 pin 与伞仓指针链一致
#
# lf-gate-fixture/action.yml 把 sdk_sha/tools_sha/products_sha 写成字面量，
# 作为 build-test/quality-gate/sanitizers 的取料锁。伞仓 gitlink 前推而这条
# pin 没跟时，CI 仍在编译旧快照：判据对照新批次的基线、被测代码却是旧批次，
# 新变更从未进门禁（历史上 products 前推后漏 bump，质量闸长期判旧树）。
# 两处指针的一致性不能靠「提交时记得改两处」，必须由门禁判断。
#
# 判据（fail-closed）：
#   1. action.yml 三个 default pin 必须存在且为 40 位 hex；
#   2. 批次模式（--pins-tsv，chain-gate 用）：与伞仓快照 TSV 的同一批指针
#      逐字相等；
#   3. 实时模式（默认，ci-consistency 用）：取伞仓默认分支解析 gitlink 后
#      与该 pin 比较：
#        - 相等：PASS；
#        - pin 是 gitlink 的祖先（伞仓已前推、pin 未跟）：FAIL，即漏 bump；
#        - gitlink 是 pin 的祖先（pin 已前推、指针链在途）：WARN 放行，推送
#          时序里 agentrt 先落 pin、伞仓随后前推，不应把正常在途判红；
#        - 互不祖先或提交对象不可得：FAIL。
#
# 用法：
#   check-fixture-pins.sh [repo-root]                   # 实时模式
#   check-fixture-pins.sh [repo-root] --pins-tsv <tsv>  # 批次模式
#   check-fixture-pins.sh --selftest
# 退出：0 通过；1 漂移/缺失；2 用法或环境错误
set -uo pipefail

HUB_URL='https://github.com/openairymax/airymaxhub.git'
AW_URL='https://github.com/openairymax/agent-workload.git'
SDK_URL='https://github.com/openairymax/sdk.git'
PRODUCTS_URL='https://github.com/openairymax/products.git'
TOOLS_URL='https://github.com/openairymax/tools.git'

die() {
    echo "::error::$*" >&2
    exit 2
}

# gitlink_of <repo-dir> <rev> <path>：只取提交类条目，空值即指针缺失。
gitlink_of() {
    git -C "$1" ls-tree "$2" "$3" | awk '$2 == "commit" { print $3; exit }'
}

# extract_pin <action-file> <key>：读两级缩进 key 下的 default 值。
extract_pin() {
    local action="$1" key="$2"
    awk -v key="  ${key}:" '
        $0 == key { found = 1; next }
        found && /^  [A-Za-z0-9_]+:[[:space:]]*$/ { exit }
        found && /^[[:space:]]+default:/ {
            line = $0
            sub(/^[[:space:]]+default:[[:space:]]*/, "", line)
            gsub(/^["\047]|["\047]$/, "", line)
            print line
            exit
        }
    ' "$action"
}

validate_pin() {
    local name="$1" val="$2"
    if [[ ! "$val" =~ ^[0-9a-f]{40}$ ]]; then
        echo "::error::lf-gate-fixture ${name} 缺失或非法（期望 40 位 hex，实际 '${val}'）" >&2
        return 1
    fi
    return 0
}

load_action_pins() {
    local action="$1" rc=0
    SDK_PIN="$(extract_pin "$action" sdk_sha)"
    TOOLS_PIN="$(extract_pin "$action" tools_sha)"
    PRODUCTS_PIN="$(extract_pin "$action" products_sha)"
    validate_pin sdk_sha "$SDK_PIN" || rc=1
    validate_pin tools_sha "$TOOLS_PIN" || rc=1
    validate_pin products_sha "$PRODUCTS_PIN" || rc=1
    return "$rc"
}

clone_retry() {
    local url="$1" dir="$2" i
    for i in 1 2 3; do
        rm -rf "$dir"
        if git clone -q --filter=blob:none --no-checkout "$url" "$dir" 2>/dev/null; then
            return 0
        fi
        rm -rf "$dir"
        if git clone -q --no-checkout "$url" "$dir" 2>/dev/null; then
            return 0
        fi
        sleep $((i * 2))
    done
    echo "::error::check-fixture-pins: 取料失败 ${url}" >&2
    return 1
}

ensure_commit() {
    local dir="$1" sha="$2"
    git -C "$dir" cat-file -e "${sha}^{commit}" 2>/dev/null && return 0
    git -C "$dir" fetch -q --filter=blob:none origin "$sha" 2>/dev/null \
        || git -C "$dir" fetch -q --depth 1 origin "$sha" 2>/dev/null \
        || return 1
    git -C "$dir" cat-file -e "${sha}^{commit}" 2>/dev/null
}

# check_leg <逻辑名> <pin> <伞仓 gitlink> <叶子仓目录>
check_leg() {
    local name="$1" pin="$2" expected="$3" repo="$4"
    if [ "$pin" = "$expected" ]; then
        echo "ok: ${name} pin ${pin} 与伞仓 gitlink 一致"
        return 0
    fi
    if ! ensure_commit "$repo" "$pin" || ! ensure_commit "$repo" "$expected"; then
        echo "::error::${name} pin ${pin} 与伞仓 gitlink ${expected} 不一致，且提交对象不可得" >&2
        return 1
    fi
    if git -C "$repo" merge-base --is-ancestor "$pin" "$expected"; then
        echo "::error::${name} pin ${pin} 落后于伞仓 gitlink ${expected}（漏 bump）" >&2
        return 1
    fi
    if git -C "$repo" merge-base --is-ancestor "$expected" "$pin"; then
        echo "warn: ${name} pin ${pin} 领先于伞仓 gitlink ${expected}（指针链前推在途）"
        return 0
    fi
    echo "::error::${name} pin ${pin} 与伞仓 gitlink ${expected} 分叉" >&2
    return 1
}

run_batch() {
    local action="$1" tsv="$2"
    local sdk_expected="" tools_expected="" products_expected="" rel sha rc=0
    [ -f "$tsv" ] || die "缺少快照 TSV: $tsv"
    load_action_pins "$action" || return 1
    while IFS=$'\t' read -r rel sha _; do
        case "$rel" in
            tools) tools_expected="$sha" ;;
            agent-workload/sdk) sdk_expected="$sha" ;;
            agent-workload/products) products_expected="$sha" ;;
        esac
    done < "$tsv"
    [ -n "$tools_expected" ] || {
        echo "::error::快照缺少 tools 指针" >&2
        rc=1
    }
    [ -n "$sdk_expected" ] || {
        echo "::error::快照缺少 agent-workload/sdk 指针" >&2
        rc=1
    }
    [ -n "$products_expected" ] || {
        echo "::error::快照缺少 agent-workload/products 指针" >&2
        rc=1
    }
    [ "$rc" -eq 0 ] || return 1
    compare_exact() {
        local name="$1" pin="$2" expected="$3"
        if [ "$pin" = "$expected" ]; then
            echo "ok: ${name} pin ${pin} 与批次 gitlink 一致"
        else
            echo "::error::${name} pin ${pin} 与批次 gitlink ${expected} 不一致" >&2
            rc=1
        fi
    }
    compare_exact tools "$TOOLS_PIN" "$tools_expected"
    compare_exact sdk "$SDK_PIN" "$sdk_expected"
    compare_exact products "$PRODUCTS_PIN" "$products_expected"
    return "$rc"
}

run_live() {
    local root="$1"
    local action="$root/.github/actions/lf-gate-fixture/action.yml"
    local hub_rev tools_gitlink aw_gitlink sdk_gitlink products_gitlink rc=0
    [ -f "$action" ] || die "缺少 action 文件: $action"
    load_action_pins "$action" || return 1
    td=""
    td="$(mktemp -d)" || die "mktemp 失败"
    trap 'rm -rf "$td"' EXIT
    clone_retry "$HUB_URL" "$td/hub" || return 1
    hub_rev="$(git -C "$td/hub" rev-parse HEAD)" || die "无法解析伞仓 HEAD"
    tools_gitlink="$(gitlink_of "$td/hub" "$hub_rev" tools)"
    aw_gitlink="$(gitlink_of "$td/hub" "$hub_rev" agent-workload)"
    [ -n "$tools_gitlink" ] || {
        echo "::error::伞仓 ${hub_rev} 缺少 tools gitlink" >&2
        return 1
    }
    [ -n "$aw_gitlink" ] || {
        echo "::error::伞仓 ${hub_rev} 缺少 agent-workload gitlink" >&2
        return 1
    }
    clone_retry "$AW_URL" "$td/aw" || return 1
    ensure_commit "$td/aw" "$aw_gitlink" || {
        echo "::error::伞仓指向的 agent-workload ${aw_gitlink} 不可取" >&2
        return 1
    }
    sdk_gitlink="$(gitlink_of "$td/aw" "$aw_gitlink" sdk)"
    products_gitlink="$(gitlink_of "$td/aw" "$aw_gitlink" products)"
    [ -n "$sdk_gitlink" ] || {
        echo "::error::agent-workload ${aw_gitlink} 缺少 sdk gitlink" >&2
        return 1
    }
    [ -n "$products_gitlink" ] || {
        echo "::error::agent-workload ${aw_gitlink} 缺少 products gitlink" >&2
        return 1
    }
    if [ "$TOOLS_PIN" != "$tools_gitlink" ]; then
        clone_retry "$TOOLS_URL" "$td/tools" || return 1
    fi
    check_leg tools "$TOOLS_PIN" "$tools_gitlink" "$td/tools" || rc=1
    if [ "$SDK_PIN" != "$sdk_gitlink" ]; then
        clone_retry "$SDK_URL" "$td/sdk" || return 1
    fi
    check_leg sdk "$SDK_PIN" "$sdk_gitlink" "$td/sdk" || rc=1
    if [ "$PRODUCTS_PIN" != "$products_gitlink" ]; then
        clone_retry "$PRODUCTS_URL" "$td/products" || return 1
    fi
    check_leg products "$PRODUCTS_PIN" "$products_gitlink" "$td/products" || rc=1
    return "$rc"
}

selftest() {
    td=""
    td="$(mktemp -d)" || die "mktemp 失败"
    trap 'rm -rf "$td"' EXIT
    mkdir -p "$td/r" "$td/root/.github/actions/lf-gate-fixture"
    local gc="$td/gitconfig"
    : > "$gc"
    local pair name repo
    for pair in "airymaxhub:hub" "agent-workload:aw" "sdk:sdk" "products:products" "tools:tools"; do
        name="${pair%%:*}"
        repo="${pair#*:}"
        mkdir -p "$td/r/$repo"
        git init -q "$td/r/$repo"
        git -C "$td/r/$repo" symbolic-ref HEAD refs/heads/main
        printf '[url "file://%s"]\n\tinsteadOf = https://github.com/openairymax/%s.git\n' \
            "$td/r/$repo" "$name" >> "$gc"
    done

    mk_leaf_commit() { # repo msg
        git -C "$1" -c user.name=ci -c user.email=ci@selftest \
            commit -q --allow-empty -m "$2"
        git -C "$1" rev-parse HEAD
    }
    mk_links_commit() { # repo msg path sha [path sha ...]
        local repo="$1" msg="$2" tree c
        shift 2
        rm -f "$repo/.git/index"
        while [ $# -gt 0 ]; do
            git -C "$repo" update-index --add --cacheinfo "160000,$2,$1" || return 1
            shift 2
        done
        tree="$(git -C "$repo" write-tree)" || return 1
        c="$(git -C "$repo" -c user.name=ci -c user.email=ci@selftest \
            commit-tree "$tree" -m "$msg")" || return 1
        printf '%s' "$c"
    }

    local t1 t2 s1 s2 p1 p2
    t1="$(mk_leaf_commit "$td/r/tools" t1)"
    t2="$(mk_leaf_commit "$td/r/tools" t2)"
    s1="$(mk_leaf_commit "$td/r/sdk" s1)"
    s2="$(mk_leaf_commit "$td/r/sdk" s2)"
    mk_leaf_commit "$td/r/products" pbase >/dev/null
    git -C "$td/r/products" checkout -q -b side
    p2="$(mk_leaf_commit "$td/r/products" p2)"
    git -C "$td/r/products" checkout -q main
    p1="$(mk_leaf_commit "$td/r/products" p1)"

    local a_all a_s2 a_div h_all h_s2 h_div
    a_all="$(mk_links_commit "$td/r/aw" a_all sdk "$s2" products "$p2")" || return 1
    a_s2="$(mk_links_commit "$td/r/aw" a_s2 sdk "$s1" products "$p2")" || return 1
    a_div="$(mk_links_commit "$td/r/aw" a_div sdk "$s2" products "$p1")" || return 1
    h_all="$(mk_links_commit "$td/r/hub" h_all tools "$t2" agent-workload "$a_all")" || return 1
    h_s2="$(mk_links_commit "$td/r/hub" h_s2 tools "$t2" agent-workload "$a_s2")" || return 1
    h_div="$(mk_links_commit "$td/r/hub" h_div tools "$t2" agent-workload "$a_div")" || return 1

    write_action() { # sdk tools products
        cat > "$td/root/.github/actions/lf-gate-fixture/action.yml" <<EOF
name: selftest
runs:
  using: composite
  steps:
    - run: echo selftest
inputs:
  sdk_sha:
    description: 'sdk'
    required: false
    default: '$1'
  tools_sha:
    description: 'tools'
    required: false
    default: '$2'
  products_sha:
    description: 'products'
    required: false
    default: '$3'
  legs:
    description: 'legs'
    required: false
    default: 'sdk tools products'
EOF
    }

    run_case() { # expect-rc desc args...
        local want="$1" desc="$2"
        shift 2
        GIT_CONFIG_GLOBAL="$gc" GIT_CONFIG_SYSTEM=/dev/null \
            bash "$SELF" "$@" >"$td/log" 2>&1
        local got=$?
        if [ "$got" != "$want" ]; then
            echo "check-fixture-pins selftest: ${desc} 期望 rc=${want} 实际 rc=${got}" >&2
            sed 's/^/  /' "$td/log" >&2
            return 1
        fi
        return 0
    }

    git -C "$td/r/hub" update-ref refs/heads/main "$h_all"
    write_action "$s2" "$t2" "$p2"
    run_case 0 "全等" "$td/root" || return 1

    write_action "$s2" "$t1" "$p2"
    run_case 1 "pin 落后（伞仓前推、pin 未跟）" "$td/root" || return 1

    git -C "$td/r/hub" update-ref refs/heads/main "$h_s2"
    write_action "$s2" "$t2" "$p2"
    run_case 0 "pin 领先（指针链前推在途）" "$td/root" || return 1

    git -C "$td/r/hub" update-ref refs/heads/main "$h_div"
    write_action "$s2" "$t2" "$p2"
    run_case 1 "pin 与 gitlink 分叉" "$td/root" || return 1

    git -C "$td/r/hub" update-ref refs/heads/main "$h_all"
    write_action "$s2" "$t2" "$p2"
    printf 'tools\t%s\turl\nagent-workload/sdk\t%s\turl\nagent-workload/products\t%s\turl\n' \
        "$t2" "$s2" "$p2" > "$td/pins-ok.tsv"
    run_case 0 "批次模式一致" "$td/root" --pins-tsv "$td/pins-ok.tsv" || return 1
    printf 'tools\t%s\turl\nagent-workload/sdk\t%s\turl\nagent-workload/products\t%s\turl\n' \
        "$t1" "$s2" "$p2" > "$td/pins-bad.tsv"
    run_case 1 "批次模式不一致" "$td/root" --pins-tsv "$td/pins-bad.tsv" || return 1

    write_action "" "$t2" "$p2"
    run_case 1 "pin 缺失" "$td/root" || return 1

    echo "check-fixture-pins selftest: PASS（七例：全等/落后判红/领先放行/分叉判红/批次一致/批次不一致判红/缺 pin 判红）"
    return 0
}

SELF="$0"

if [ "${1:-}" = "--selftest" ]; then
    selftest
    exit $?
fi

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
    sed -n '1,30p' "$0"
    exit 0
fi

root="."
tsv=""
while [ $# -gt 0 ]; do
    case "$1" in
        --pins-tsv)
            shift
            [ $# -gt 0 ] || die "--pins-tsv 缺少取值"
            tsv="$1"
            ;;
        -*) die "未知参数: $1" ;;
        *)
            root="$1"
            ;;
    esac
    shift
done

action="$root/.github/actions/lf-gate-fixture/action.yml"
[ -f "$action" ] || die "缺少 action 文件: $action"
if [ -n "$tsv" ]; then
    run_batch "$action" "$tsv"
    exit $?
fi
run_live "$root"
exit $?
