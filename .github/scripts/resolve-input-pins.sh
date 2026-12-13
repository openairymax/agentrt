#!/bin/bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# 取料快照解析（门禁输入的唯一权威指针）
#
# 用法: resolve-input-pins.sh <hub-git-dir> <out-file> [rev]
#
# 门禁判的是一组仓的树，而这组树此前由各仓远端 main 的 tip 现场决定：
# 同一个 agentrt 提交重跑两次可能判到两棵不同的树，结论无法复现；推送
# 时序夹在半途时还会判到一棵任何提交都没有声明过的组合（历史上以
# 「按失败文本复跑」「按 ls-remote 比 tip」两种症状级判据兜过，都不回答
# 「本次判的到底是哪一批」）。
#
# 唯一权威指针是伞仓（airymaxhub）的 gitlink：发行本身就是一条指针链
# （伞仓 → agent-workload/tools/docs → products/ecosystem/sdk → 叶子），
# 链上的组合是唯一被声明过的批次。本脚本把它解析成一张 TSV：
#
#   <逻辑路径>\t<sha>\t<取料 URL>
#
# 逻辑路径与门禁脚本的 PROJECT_ROOT 布局同形（agent-workload/products 等），
# 取料侧（apply-input-pins.sh）与漂移判据（quality-gate.yml）共用本表，
# URL 映射只此一处，避免「同一仓两个地址」的二副本。
#
# 退出码: 0 = 快照已落盘；1 = 指针缺失或取不到（fail-closed，不猜默认分支）。
set -euo pipefail

# 自证：本脚本的全部价值在「指针不全时拒绝产出快照」。正向路径每次真实
# 门禁运行都会被走到（解析不出即整条质量腿死），反向路径只有注入才看得见
# ——没有这一段，「缺 gitlink 也照样给出一张残表」不会产生任何信号。
selftest() {
    local rc
    td="$(mktemp -d)"
    trap 'rm -rf "$td"' EXIT
    rc=0
    git -C "$td" rev-parse --git-dir >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || { echo "resolve-input-pins selftest: 非 git 目录未被拒绝" >&2; return 1; }
    local probe="$td/probe"
    git init -q "$probe"
    : > "$probe/README"
    git -C "$probe" add README
    git -C "$probe" -c user.email=ci@selftest -c user.name=ci commit -qm probe
    rc=0
    bash "$0" "$probe" "$td/out.tsv" >/dev/null 2>&1 || rc=$?
    [ "$rc" -eq 1 ] || { echo "resolve-input-pins selftest: 缺 agent-workload gitlink 未判失败（rc=${rc}）" >&2; return 1; }
    [ ! -s "$td/out.tsv" ] || { echo "resolve-input-pins selftest: 失败时仍产出快照" >&2; return 1; }
    echo "resolve-input-pins selftest: PASS（非 git 目录拒绝 / 缺 gitlink 拒绝且不落残表）"
}

if [ "${1:-}" = "selftest" ]; then
    selftest
    exit $?
fi

hub="${1:?usage: resolve-input-pins.sh <hub-git-dir> <out-file> [rev]}"
out="${2:?usage: resolve-input-pins.sh <hub-git-dir> <out-file> [rev]}"
rev="${3:-HEAD}"

git -C "$hub" rev-parse --git-dir >/dev/null 2>&1 || {
    echo "resolve-input-pins: not a git tree: ${hub}" >&2
    exit 2
}

url_of() {
    case "$1" in
        docs) printf '%s' 'https://atomgit.com/openairymax/docs.git' ;;
        *)    printf 'https://github.com/openairymax/%s.git' "${1#agent-workload/}" ;;
    esac
}

gitlink_of() {
    git -C "$hub" ls-tree "$1" "$2" | awk '$2 == "commit" { print $3; exit }'
}

aw="$(gitlink_of "$rev" agent-workload)"
[ -n "$aw" ] || {
    echo "resolve-input-pins: umbrella gitlink missing: agent-workload (rev=${rev})" >&2
    exit 1
}

# 二级指针在 agent-workload 的树里。伞仓克隆为 blob:none + no-checkout，
# 该提交的对象通常尚未取到；按 sha 精确取一条，不拉整条历史。
if ! git -C "$hub" cat-file -e "${aw}^{commit}" 2>/dev/null; then
    git -C "$hub" fetch -q --depth 1 origin "$aw" || {
        echo "resolve-input-pins: agent-workload pin ${aw} not fetchable from mirror" >&2
        exit 1
    }
fi

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

printf 'agent-workload\t%s\t%s\n' "$aw" "$(url_of agent-workload)" >> "$tmp"

for rel in tools docs; do
    pin="$(gitlink_of "$rev" "$rel")"
    [ -n "$pin" ] || {
        echo "resolve-input-pins: umbrella gitlink missing: ${rel} (rev=${rev})" >&2
        exit 1
    }
    printf '%s\t%s\t%s\n' "$rel" "$pin" "$(url_of "$rel")" >> "$tmp"
done

for rel in products ecosystem sdk; do
    pin="$(gitlink_of "$aw" "$rel")"
    [ -n "$pin" ] || {
        echo "resolve-input-pins: agent-workload gitlink missing: ${rel} (rev=${aw})" >&2
        exit 1
    }
    printf 'agent-workload/%s\t%s\t%s\n' "$rel" "$pin" "$(url_of "agent-workload/${rel}")" >> "$tmp"
done

mv "$tmp" "$out"
trap - EXIT
cat "$out"
