#!/bin/bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# 按快照取料（门禁输入的唯一取料实现）
#
# 用法: apply-input-pins.sh <snapshot-tsv> <PROJECT_ROOT>
#       apply-input-pins.sh selftest      # 双源取料判据自证（纯本地，无网络）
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


# 同名镜像域：SSoT 在 atomgit、镜像在 GitHub，两侧由同步作业按周期对齐。
mirror_url() {
    printf 'https://github.com/openairymax/%s.git\n' "${1#agent-workload/}"
}

# 取钉定对象：先问快照给出的权威 URL，再问镜像，两者都失手才退避重试。
# 只重试单一 URL 会把「另一端已经拿到、恰好这一端还没同步」变成停线，而
# 停线红因与被判的树无关：run 49201127347 判 docs 3eab390 不可达，同一
# sha 在镜像侧一直可达。取料来源不影响判据——判的是哪棵树只由 sha 断言
# 决定（下方 checkout 后仍强制 HEAD == sha）。
take_pin() {
    local dir="$1" sha="$2" url="$3" alt="$4"
    git -C "$dir" fetch -q "$url" "$sha" 2>/dev/null && return 0
    if [ -n "$alt" ] && [ "$alt" != "$url" ] &&
        git -C "$dir" fetch -q "$alt" "$sha" 2>/dev/null; then
        echo "apply-input-pins: ${sha:0:7} taken from ${alt} (${url} lagging)" >&2
        return 0
    fi
    return 1
}

# 两源都取不到时才退避重试（同步作业在跑，延迟可能只是分钟级）。
# 不回落其它分支：回落等于判另一棵树，红因将不可归因。
fetch_pin() {
    local dir="$1" sha="$2" url="$3" alt="$4" attempt
    for attempt in 1 2 3; do
        take_pin "$dir" "$sha" "$url" "$alt" && return 0
        [ "$attempt" = 3 ] && break
        sleep $((attempt * 20))
    done
    echo "apply-input-pins: pin ${sha:0:7} not reachable at ${url} nor ${alt}" >&2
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
    local rel="$1" sha="$2" url="$3" dir="${root}/$1" got alt
    alt="$(mirror_url "$rel")"
    mkdir -p "$(dirname "$dir")"
    if [ ! -d "$dir/.git" ]; then
        rm -rf "$dir"
        clone_any "$url" "$dir" \
            || clone_any "$alt" "$dir" \
            || {
                echo "apply-input-pins: clone failed: ${rel} (${url})" >&2
                return 1
            }
    fi
    if ! git -C "$dir" cat-file -e "${sha}^{commit}" 2>/dev/null; then
        fetch_pin "$dir" "$sha" "$url" "$alt" || return 1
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

# 自证：取料来源切换必须可判、且判据只看 sha。
#   正例 1：权威端有该对象 → 从权威端取，成功。
#   正例 2：权威端缺、镜像端有 → 从镜像端取，成功（run 49201127347 的形态）。
#   反例：两端都没有 → 必须判红；此时若「成功」即等于判了一棵没有声明的树。
selftest() {
    local tmp c1 c2 c3 rc=0
    tmp="$(mktemp -d)"
    git init -q "$tmp/src"
    git -C "$tmp/src" -c user.email=ci@invalid -c user.name=ci \
        commit -q --allow-empty -m one
    c1="$(git -C "$tmp/src" rev-parse HEAD)"
    git -C "$tmp/src" -c user.email=ci@invalid -c user.name=ci \
        commit -q --allow-empty -m two
    c2="$(git -C "$tmp/src" rev-parse HEAD)"
    git -C "$tmp/src" -c user.email=ci@invalid -c user.name=ci \
        commit -q --allow-empty -m three
    c3="$(git -C "$tmp/src" rev-parse HEAD)"
    # a.git 停在 c1（权威端滞后），b.git 到 c2（镜像端已到位），c3 未推任何一端
    git init -q --bare "$tmp/a.git"
    git init -q --bare "$tmp/b.git"
    git -C "$tmp/src" push -q "$tmp/a.git" "$c1:refs/heads/main"
    git -C "$tmp/src" push -q "$tmp/b.git" "$c2:refs/heads/main"
    git init -q "$tmp/probe"
    git -C "$tmp/probe" remote add origin "$tmp/a.git"
    git -C "$tmp/probe" fetch -q origin main

    take_pin "$tmp/probe" "$c1" "$tmp/a.git" "$tmp/b.git" \
        || { echo "selftest: authority source must serve its own object" >&2; rc=1; }
    take_pin "$tmp/probe" "$c2" "$tmp/a.git" "$tmp/b.git" \
        || { echo "selftest: mirror fallback must serve a missing pin" >&2; rc=1; }
    git -C "$tmp/probe" cat-file -e "${c2}^{commit}" 2>/dev/null \
        || { echo "selftest: fallback claimed success but object is absent" >&2; rc=1; }
    if take_pin "$tmp/probe" "$c3" "$tmp/a.git" "$tmp/b.git"; then
        echo "selftest: an unpublished pin must fail closed" >&2
        rc=1
    fi
    rm -rf "$tmp"
    return $rc
}

if [ "${1:-}" = selftest ]; then
    selftest
    exit $?
fi

snap="${1:?usage: apply-input-pins.sh <snapshot-tsv> <PROJECT_ROOT>}"
root="${2:?usage: apply-input-pins.sh <snapshot-tsv> <PROJECT_ROOT>}"

[ -s "$snap" ] || { echo "apply-input-pins: empty snapshot: ${snap}" >&2; exit 1; }

while IFS=$'\t' read -r rel sha url; do
    [ -n "${rel:-}" ] || continue
    apply_one "$rel" "$sha" "$url"
done < "$snap"
