#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# leaf-dataset.sh — 叶仓检查的一体化取料（CI 收口到 agentrt/.github 后）
#
# 用法: leaf-dataset.sh <dest-dir> <mode>...
#   mode: ecosystem | products | sdk | sdk-python | agentrt
#
# 语义：整个 agent-workload 的流水线宿主只保留 agentrt/.github（2026-12），
# 叶仓各自 .github 的检查已迁入 agentrt 工作流。取料仍按唯一权威指针——
# 伞仓（airymaxhub）gitlink 链解析出的钉定快照——而不跟各叶仓 tip：
#   airymaxhub → agent-workload → {ecosystem,sdk,products,agentrt}
# 解析与取料复用 resolve-input-pins.sh / apply-input-pins.sh 单点实现，
# 不在此复制第二套指针逻辑。
#
# 嵌套子模块按钉定 gitlink 物化，对镜像同步的秒级滞后做有限退避重试；
# 耗尽仍硬失败（不掩盖真正缺失的提交）。
set -euo pipefail

dest="${1:?usage: leaf-dataset.sh <dest-dir> <mode>...}"
shift
[ "$#" -gt 0 ] || { echo "leaf-dataset: at least one mode required" >&2; exit 2; }

export GIT_TERMINAL_PROMPT=0

scripts_dir="$(cd "$(dirname "$0")" && pwd)"

# 私有叶仓/镜像的 PAT 写入 ~/.netrc（与 init-submodules.sh 同口径）。
if [ -n "${GH_TOKEN:-}" ]; then
    printf 'machine github.com\n  login x-access-token\n  password %s\n' \
        "${GH_TOKEN}" > "${HOME}/.netrc"
    chmod 600 "${HOME}/.netrc"
fi

row_of() {
    case "$1" in
        agentrt) printf 'agent-workload/agentrt' ;;
        *)       printf 'agent-workload/%s' "$1" ;;
    esac
}

selected="$dest/.selected-pins.tsv"
mkdir -p "$dest"
: > "$selected"
want_agentrt=0
rows_file="$dest/.rows"
: > "$rows_file"
for mode in "$@"; do
    case "$mode" in
        ecosystem|products|sdk|sdk-python)
            printf '%s\n' "$(row_of "$mode")" >> "$rows_file"
            ;;
        agentrt) printf 'agent-workload/agentrt\n' >> "$rows_file"; want_agentrt=1 ;;
        *) echo "leaf-dataset: unknown mode: ${mode}" >&2; exit 2 ;;
    esac
done
# sdk-python 与 sdk 同属 sdk 仓取料面，去重后只取一次。
rows_file="$dest/.rows.dedup"
sed 's#^agent-workload/sdk-python$#agent-workload/sdk#' \
    "$dest/.rows" | awk '!seen[$0]++' > "$rows_file"

hub="$dest/umbrella"
if [ ! -d "$hub/.git" ]; then
    rm -rf "$hub"
    git clone -q --filter=blob:none --no-checkout \
        https://github.com/openairymax/airymaxhub.git "$hub" \
        || { echo "::error::umbrella unavailable, leaf pins unresolvable"; exit 1; }
fi

all_pins="$dest/.all-pins.tsv"
if [ "$want_agentrt" = 1 ]; then
    bash "$scripts_dir/resolve-input-pins.sh" --with-agentrt "$hub" "$all_pins" >/dev/null
else
    bash "$scripts_dir/resolve-input-pins.sh" "$hub" "$all_pins" >/dev/null
fi

while IFS= read -r row; do
    [ -n "$row" ] || continue
    awk -F'\t' -v k="$row" '$1 == k' "$all_pins" >> "$selected"
done < "$rows_file"
[ -s "$selected" ] || {
    echo "::error::leaf-dataset: resolved pins missing for modes: $*" >&2
    exit 1
}

snap="$dest/snap"
mkdir -p "$snap"
bash "$scripts_dir/apply-input-pins.sh" "$selected" "$snap"

with_retry() {
    local label="$1"
    shift
    local attempt
    for attempt in 1 2 3 4 5; do
        if "$@"; then
            echo "[OK] ${label} (attempt ${attempt})"
            return 0
        fi
        echo "::warning::${label} failed (attempt ${attempt}/5)"
        [ "$attempt" = 5 ] || sleep $((attempt * 15))
    done
    echo "::error::${label} unavailable after 5 attempts" >&2
    return 1
}

init_all_submodules() {
    local repo="$1" label="$2"
    git -C "$repo" submodule sync --recursive >/dev/null 2>&1 || true
    with_retry "${label} submodules at pinned commits" \
        git -C "$repo" submodule update --init --recursive --jobs 4
}

for mode in "$@"; do
    rel="$(row_of "$mode")"
    # sdk-python 是 sdk 管理仓的叶子，物化路径仍在 sdk 仓下。
    rel="${rel/agent-workload\/sdk-python/agent-workload/sdk}"
    repo="$snap/$rel"
    case "$mode" in
        ecosystem|products|sdk)
            init_all_submodules "$repo" "$mode"
            ;;
        sdk-python)
            # 仅物化 sdk-python（ecosystem 测试的 agentrt 绑定依赖）；
            # 其余 sdk 语言腿不在本模式展开。
            git -C "$repo" submodule sync sdk-python >/dev/null 2>&1 || true
            with_retry "sdk-python submodule at pinned commit" \
                git -C "$repo" submodule update --init --depth 1 sdk-python
            ;;
        agentrt)
            # 仅需 commons 的 schema 头文件与 VERSION 供 tui 构建脚本消费；
            # atoms 等私有叶仓不在叶仓检查面展开。
            git -C "$repo" submodule sync commons >/dev/null 2>&1 || true
            with_retry "agentrt commons at pinned commit" \
                git -C "$repo" submodule update --init --depth 1 commons
            ;;
    esac
done

printf '%s\n' "$snap"
