#!/bin/bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# 取料快照解析（门禁输入的唯一权威指针）
#
# 用法: resolve-input-pins.sh [--with-agentrt] <hub-git-dir> <out-file> [rev]
#
# --with-agentrt：额外解析 agent-workload 树里的 agentrt 指针（第七行）。默认
# 不解析——门禁面判的是「触发器自己的工作区」，agentrt 由调用方以工作区接入；
# 指针链面（chain-gate）判的是「伞仓声明的整批」，agentrt 也必须来自指针。
#
# 门禁判的是一组仓的树，而这组树此前由各仓远端 main 的 tip 现场决定：
# 同一个 agentrt 提交重跑两次可能判到两棵不同的树，结论无法复现；推送
# 时序夹在半途时还会判到一棵任何提交都没有声明过的组合（历史上以
# 「按失败文本复跑」「按 ls-remote 比 tip」两种症状级判据兜过，都不回答
# 「本次判的到底是哪一批」）。
#
# 唯一权威指针是伞仓（airymaxhub）的 gitlink：发行本身就是一条指针链
# （伞仓 → agent-workload/tools/docs → 二级仓 → 叶子），链上的组合是唯一
# 被声明过的批次。本脚本把它解析成一张 TSV：
#
#   <逻辑路径>\t<sha>\t<取料 URL>
#
# 逻辑路径与门禁脚本的 PROJECT_ROOT 布局同形（agent-workload/products 等），
# 取料侧（apply-input-pins.sh）与漂移判据（quality-gate.yml）共用本表，
# URL 映射只此一处，避免「同一仓两个地址」的二副本。
#
# 退出码: 0 = 快照已落盘；1 = 指针缺失或取不到（fail-closed，不猜默认分支）；
#         2 = 入参环境错误。
set -euo pipefail

url_of() {
    case "$1" in
        docs) printf '%s' 'https://atomgit.com/openairymax/docs.git' ;;
        *)    printf 'https://github.com/openairymax/%s.git' "${1#agent-workload/}" ;;
    esac
}

# gitlink_of <repo-dir> <rev> <path>：只取提交类条目，目录/文件类返回空。
# 空值即「指针缺失」，由调用点判红——不拿默认分支兜底。
gitlink_of() {
    git -C "$1" ls-tree "$2" "$3" | awk '$2 == "commit" { print $3; exit }'
}

# 二级指针在 agent-workload 自己的对象库里：伞仓只存一条 gitlink（裸提交
# id），不含被引用仓的任何对象，对子模块提交跑 ls-tree 只会得到
# "not a tree object"。故按需取一份 blob:none 部分克隆，只读树、不落工作树。
# 钉定提交若不在默认分支历史里（谱系重写），按 sha 定向取一条，取不到即停。
aw_clone() {
    local dir="$1" sha="$2" url
    url="$(url_of agent-workload)"
    git clone -q --filter=blob:none --no-checkout "$url" "$dir" 2>/dev/null \
        || git clone -q --no-checkout "$url" "$dir" || return 1
    if git -C "$dir" cat-file -e "${sha}^{commit}" 2>/dev/null; then
        return 0
    fi
    git -C "$dir" fetch -q --depth 1 origin "$sha" || {
        echo "resolve-input-pins: agent-workload pin ${sha} not fetchable" >&2
        return 1
    }
}

resolve() {
    local hub="$1" rev="$2" out="$3" with_agentrt="$4" aw pin rel tmp
    # td 不设 local：EXIT trap 在函数返回后仍会引用它，set -u 下局部变量
    # 已消失，清理动作会以 unbound variable 把正常退出变成 rc=1。
    td=""
    git -C "$hub" rev-parse --git-dir >/dev/null 2>&1 || {
        echo "resolve-input-pins: not a git tree: ${hub}" >&2
        return 2
    }
    aw="$(gitlink_of "$hub" "$rev" agent-workload)"
    [ -n "$aw" ] || {
        echo "resolve-input-pins: umbrella gitlink missing: agent-workload (rev=${rev})" >&2
        return 1
    }
    td="$(mktemp -d)"
    trap 'rm -rf "$td"' EXIT
    aw_clone "$td/aw" "$aw" || return 1
    tmp="$td/pins.tsv"
    printf 'agent-workload\t%s\t%s\n' "$aw" \
        "$(url_of agent-workload)" >> "$tmp"
    for rel in tools docs; do
        pin="$(gitlink_of "$hub" "$rev" "$rel")"
        [ -n "$pin" ] || {
            echo "resolve-input-pins: umbrella gitlink missing: ${rel} (rev=${rev})" >&2
            return 1
        }
        printf '%s\t%s\t%s\n' "$rel" "$pin" "$(url_of "$rel")" >> "$tmp"
    done
    for rel in products ecosystem sdk; do
        pin="$(gitlink_of "$td/aw" "$aw" "$rel")"
        [ -n "$pin" ] || {
            echo "resolve-input-pins: agent-workload gitlink missing: ${rel} (rev=${aw})" >&2
            return 1
        }
        printf 'agent-workload/%s\t%s\t%s\n' "$rel" "$pin" \
            "$(url_of "agent-workload/${rel}")" >> "$tmp"
    done
    if [ "$with_agentrt" = 1 ]; then
        pin="$(gitlink_of "$td/aw" "$aw" agentrt)"
        [ -n "$pin" ] || {
            echo "resolve-input-pins: agent-workload gitlink missing: agentrt (rev=${aw})" >&2
            return 1
        }
        printf 'agent-workload/agentrt\t%s\t%s\n' "$pin" \
            "$(url_of agent-workload/agentrt)" >> "$tmp"
    fi
    mv "$tmp" "$out"
    trap - EXIT
    cat "$out"
}

# 自证：本脚本的全部价值在「指针不全时拒绝产出快照」，以及「二级指针从
# 被引用仓的对象库里解析」。正向路径每次真实门禁运行都会被走到，反向路径
# 只有注入才看得见——首版把二级指针当成伞仓里的树去 ls-tree，全绿的自证
# 没覆盖正向组合，于是这个缺陷只会在真流水线里以 "not a tree object" 现形。
# 夹具用 git 自身的 url 改写把 agent-workload 取料指向本地仓，脚本里不留
# 测试后门。
selftest() {
    local rc k
    td=""
    td="$(mktemp -d)"
    trap 'rm -rf "$td"' EXIT
    rc=0
    git -C "$td" rev-parse --git-dir >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || {
        echo "resolve-input-pins selftest: 非 git 目录未被拒绝" >&2
        return 1
    }
    for k in products ecosystem sdk tools docs agentrt; do
        git init -q "$td/$k"
        : > "$td/$k/README"
        git -C "$td/$k" add README
        git -C "$td/$k" -c user.email=ci@selftest -c user.name=ci \
            commit -qm "fixture ${k}"
    done
    git init -q "$td/aw"
    for k in products ecosystem sdk agentrt; do
        git -C "$td/aw" update-index --add \
            --cacheinfo "160000,$(git -C "$td/$k" rev-parse HEAD),$k"
    done
    git -C "$td/aw" -c user.email=ci@selftest -c user.name=ci commit -qm aw
    git init -q "$td/hub"
    for k in tools docs; do
        git -C "$td/hub" update-index --add \
            --cacheinfo "160000,$(git -C "$td/$k" rev-parse HEAD),$k"
    done
    git -C "$td/hub" update-index --add \
        --cacheinfo "160000,$(git -C "$td/aw" rev-parse HEAD),agent-workload"
    git -C "$td/hub" -c user.email=ci@selftest -c user.name=ci commit -qm hub
    printf '[url "file://%s/aw"]\n\tinsteadOf = https://github.com/openairymax/agent-workload.git\n' \
        "$td" > "$td/gitconfig"
    if ! GIT_CONFIG_GLOBAL="$td/gitconfig" bash "$0" "$td/hub" "$td/out.tsv" \
        > "$td/log" 2>&1; then
        echo "resolve-input-pins selftest: 正向夹具未产出快照" >&2
        sed 's/^/  /' "$td/log" >&2
        return 1
    fi
    [ "$(wc -l < "$td/out.tsv")" -eq 6 ] || {
        echo "resolve-input-pins selftest: 快照行数不是 6" >&2
        return 1
    }
    grep -qx "agent-workload/products	$(git -C "$td/products" rev-parse HEAD)	https://github.com/openairymax/products.git" \
        "$td/out.tsv" || {
        echo "resolve-input-pins selftest: 二级指针未按 agent-workload 树解析" >&2
        return 1
    }
    # agentrt 行只在 --with-agentrt 下出现：默认面判触发者工作区，多一行会
    # 让取料把工作区替换成指针树，判据与被判对象就不再是同一个提交。
    if GIT_CONFIG_GLOBAL="$td/gitconfig" bash "$0" "$td/hub" "$td/full.tsv" \
        --with-agentrt > "$td/log2" 2>&1; then
        [ "$(wc -l < "$td/full.tsv")" -eq 7 ] || {
            echo "resolve-input-pins selftest: --with-agentrt 快照行数不是 7" >&2
            return 1
        }
        grep -qx "agent-workload/agentrt	$(git -C "$td/agentrt" rev-parse HEAD)	https://github.com/openairymax/agentrt.git" \
            "$td/full.tsv" || {
            echo "resolve-input-pins selftest: agentrt 指针未按 agent-workload 树解析" >&2
            return 1
        }
    else
        echo "resolve-input-pins selftest: --with-agentrt 夹具未产出快照" >&2
        sed 's/^/  /' "$td/log2" >&2
        return 1
    fi
    git init -q "$td/bare"
    : > "$td/bare/README"
    git -C "$td/bare" add README
    git -C "$td/bare" -c user.email=ci@selftest -c user.name=ci commit -qm bare
    rc=0
    bash "$0" "$td/bare" "$td/neg.tsv" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] || {
        echo "resolve-input-pins selftest: 缺 agent-workload gitlink 未判失败（rc=${rc}）" >&2
        return 1
    }
    [ ! -s "$td/neg.tsv" ] || {
        echo "resolve-input-pins selftest: 失败时仍产出快照" >&2
        return 1
    }
    echo "resolve-input-pins selftest: PASS（正反三例：六行快照按两级指针解析 / --with-agentrt 补出第七行 / 缺 gitlink 拒绝且不落残表）"
}

if [ "${1:-}" = "selftest" ]; then
    selftest
    exit $?
fi

with_agentrt=0
pos=()
for arg in "$@"; do
    case "$arg" in
        --with-agentrt) with_agentrt=1 ;;
        *) pos+=("$arg") ;;
    esac
done
resolve "${pos[0]:?usage: resolve-input-pins.sh [--with-agentrt] <hub-git-dir> <out-file> [rev]}" \
    "${pos[2]:-HEAD}" \
    "${pos[1]:?usage: resolve-input-pins.sh [--with-agentrt] <hub-git-dir> <out-file> [rev]}" \
    "$with_agentrt"
