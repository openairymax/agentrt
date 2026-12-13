#!/bin/bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# 按快照取料（门禁输入的唯一取料实现）
#
# 用法: apply-input-pins.sh <snapshot-tsv> <PROJECT_ROOT>
#
# 快照由 resolve-input-pins.sh 产出（逻辑路径 / sha / URL）。本脚本把每个
# 逻辑路径落成 PROJECT_ROOT 下的工作树，并强制校验 HEAD == 快照 sha：
# 「克隆成功」不等于「取到了判据要求的那棵树」，镜像滞后时远端会给出
# 另一条分支的 tip，此后所有门禁都在判一棵没人声明过的树。
#
# 已存在的目录按快照重定位（fetch + detach），供漂移刷新复用同一实现，
# 避免「首次取料」与「刷新取料」两套逻辑各自演进。
#
# 退出码: 0 = 全部落位且 sha 校验通过；1 = 任一仓取不到（fail-closed）。
set -euo pipefail

snap="${1:?usage: apply-input-pins.sh <snapshot-tsv> <PROJECT_ROOT>}"
root="${2:?usage: apply-input-pins.sh <snapshot-tsv> <PROJECT_ROOT>}"

[ -s "$snap" ] || { echo "apply-input-pins: empty snapshot: ${snap}" >&2; exit 1; }

# 镜像同步滞后时，钉定 sha 可能尚未到达镜像；按退避重试，仍失败即停线，
# 不回落其它分支（回落等于判另一棵树，红因将不可归因）。
fetch_pin() {
    local dir="$1" sha="$2" url="$3" attempt
    for attempt in 1 2 3; do
        if git -C "$dir" fetch -q origin "$sha"; then
            return 0
        fi
        [ "$attempt" = 3 ] && break
        sleep $((attempt * 20))
    done
    echo "apply-input-pins: pin ${sha:0:7} not reachable at ${url}" >&2
    return 1
}

# 部分克隆（blob 惰性获取）在 GitHub 可用、在其它托管上未必可用；取料失败
# 不能因为一个优化开关而判红，故先试过滤克隆，再退回普通克隆——两者取到的
# 树由随后的 sha 断言统一约束。
clone_any() {
    local url="$1" dir="$2"
    git clone -q --filter=blob:none --no-checkout "$url" "$dir" && return 0
    rm -rf "$dir"
    git clone -q --no-checkout "$url" "$dir"
}

apply_one() {
    local rel="$1" sha="$2" url="$3" dir="${root}/$1" got
    mkdir -p "$(dirname "$dir")"
    if [ ! -d "$dir/.git" ]; then
        rm -rf "$dir"
        clone_any "$url" "$dir" \
            || clone_any "https://github.com/openairymax/${rel#agent-workload/}.git" "$dir" \
            || {
                echo "apply-input-pins: clone failed: ${rel} (${url})" >&2
                return 1
            }
    fi
    if ! git -C "$dir" cat-file -e "${sha}^{commit}" 2>/dev/null; then
        fetch_pin "$dir" "$sha" "$url" || return 1
    fi
    git -C "$dir" checkout -q --detach "$sha" || {
        echo "apply-input-pins: checkout failed: ${rel} @ ${sha}" >&2
        return 1
    }
    got="$(git -C "$dir" rev-parse HEAD)"
    [ "$got" = "$sha" ] || {
        echo "apply-input-pins: sha mismatch: ${rel} want=${sha} got=${got}" >&2
        return 1
    }
    printf '# pin: %-28s %s\n' "$rel" "${sha:0:7}"
}

while IFS=$'\t' read -r rel sha url; do
    [ -n "${rel:-}" ] || continue
    apply_one "$rel" "$sha" "$url"
done < "$snap"
