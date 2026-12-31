#!/bin/bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# 门禁数据集装配的唯一实现
#
# 用法: assemble-gate-dataset.sh <pins-tsv> <PROJECT_ROOT>
#
# 对齐 quality-gate.sh 的 PROJECT_ROOT 布局契约：
#   tools   ← GitHub 镜像（门禁脚本与校验器宿主）
#   docs    ← atomgit SSoT（Unify Design：SSoT 权威源，匿名可读）
#   ecosystem/sdk/products ← GitHub 镜像（Gate 5 跨仓校验的兄弟叶仓，
#     ecosystem 需再递归其第二层子模块；products 需再递归其叶子仓）
# agentrt 是否由本脚本落位取决于快照是否含该行（resolve-input-pins.sh
# --with-agentrt）：门禁面判「触发者工作区」，调用方在装配后自己接入；
# 指针链面判「伞仓声明的整批」，由快照把 agentrt 一并钉定。
#
# 两处调用点各写一份装配序列，会让「取什么、怎么取、取不到怎么办」出现
# 两个答案，下游门的红因也就无法归到同一套判据上。故单点实现。
# 调用方前置：先跑 `apply-input-pins.sh selftest`（取料来源自证：双源切换
# 与「两端皆缺必须判红」只在注入下可见）。自证留在各工作流的装配步骤里显式
# 出现，是为了让「这门自证是否还在跑」在流水线定义上一眼可查，而不是藏在
# 另一层脚本里。
set -euo pipefail

snap="${1:?usage: assemble-gate-dataset.sh <pins-tsv> <PROJECT_ROOT>}"
UMB="${2:?usage: assemble-gate-dataset.sh <pins-tsv> <PROJECT_ROOT>}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

[ -s "$snap" ] || { echo "assemble-gate-dataset: empty snapshot: ${snap}" >&2; exit 1; }
mkdir -p "$UMB/agent-workload"

# 取料唯一实现：按快照 clone 并强制校验 HEAD == pin。tools 亦在快照内
# （Gate 41 审基线文件的历史，故取全量提交图、blob 惰性获取；深度 1 会让
# 「脚本入库」锚点退化成浅克隆根，审计循环空转即过）。
bash "$here/apply-input-pins.sh" "$snap" "$UMB"

# docs 的 docs-workload 子模块承载 SSoT 权威源注册表等判据文件；顶层浅克隆
# 不展开子模块工作树，缺席即 Gate 7 结构性必红。子模块 URL 为 atomgit SCP
# 形式且 runner 无对应 SSH key；url.insteadOf 对 submodule update 的克隆 URL
# 实测不生效（CI 复现 Host key verification failed），直接覆写
# submodule.<name>.url 为 https 匿名拉取（公开仓，与 docs 主仓同通道）。
git -C "$UMB/docs" config submodule.docs-workload.url \
    https://atomgit.com/openairymax/docs-workload.git
git -C "$UMB/docs" submodule update --init --depth 1 -- docs-workload \
    || { echo "::error::docs docs-workload submodule unavailable, Gate 7 unjudgeable"; exit 1; }

# docs-closed 承载受辖文档本体（如 0.1.20 方案）：Gate 45 DocConsistency 以
# 「受辖文档缺席（fail-closed）」判红，其根因即此处未 init（run 40884260525
# 实证）。闭源属性与 docs-linux 同（无公网镜像，匿名 https 被拒），走同一
# oauth2 覆写模式；token 缺失时退回匿名，取不到即本步直接判红。
docs_sub() {
    local name="$1" gate="$2" url attempt
    url="https://atomgit.com/openairymax/${name}.git"
    if [ -n "${ATOMGIT_TOKEN:-}" ]; then
        git -C "$UMB/docs" config "submodule.${name}.url" \
            "https://oauth2:${ATOMGIT_TOKEN}@atomgit.com/openairymax/${name}.git"
    else
        git -C "$UMB/docs" config "submodule.${name}.url" "$url"
    fi
    # 闭源 docs 无公网镜像，atomgit 传输偶发 TLS 断流（run 50002485817 见
    # curl 56 GnuTLS recv error）：仅靠自动重试之外再补显式退避，避免一次
    # 瞬时失败直接判整批不可判。
    for attempt in 1 2 3; do
        git -C "$UMB/docs" submodule update --init --depth 1 -- "$name" \
            && return 0
        if [ "$attempt" = 3 ]; then
            break
        fi
        sleep $((attempt * 20))
    done
    echo "::error::docs ${name} submodule unavailable, ${gate} unjudgeable"
    exit 1
}
docs_sub docs-closed "Gate 45"
# docs-workload 的 50-engineering-standards 是指向
# ../docs-linux/50-engineering-standards 的 symlink（跨子模块依赖），
# docs-linux 不 init 则 symlink 悬空，Gate 7 依旧找不到 09-ssot-registry.md。
docs_sub docs-linux "Gate 7"

# products/ecosystem/sdk 已由 apply-input-pins.sh 按伞仓二级 gitlink 落位并
# 校验 sha。L-9 补丁回流判据以 commit 是否在 HEAD 祖先链上为唯一口径，浅克隆
# 只带一条提交会让历史回流点一律「not found」（run 464e29 实证）；取料侧
# 统一用 blob:none 全量提交图，祖先链完整而 blob 仍按需惰性获取。
for r in ecosystem sdk products; do
    [ -d "$UMB/agent-workload/$r/.git" ] \
        || { echo "::error::$r not materialized from pin, cross-repo gates unjudgeable"; exit 1; }
done

# sdk 的 tui 子模块承载启动器与 TUI 判据面：G38-4 的 launcher_profile_parse
# 直接读取 tui/scripts/airymaxrt。顶层浅克隆不含子模块工作树，缺席即该探针
# 结构性红（run #369 实证）。tui 为公开仓，相对 URL 经 https 匿名解析。
if [ -d "$UMB/agent-workload/sdk" ]; then
    git -C "$UMB/agent-workload/sdk" submodule update --init --depth 1 -- tui \
        || { echo "::error::sdk tui submodule unavailable, G38 launcher probe unjudgeable"; exit 1; }
    # sdk-python 承载 `agentrt` Python 包：Gate 46 的 skills 守卫在插件模块内
    # `from agentrt.plugin_types import ...`，其源码兜底路径正是
    # agent-workload/sdk/sdk-python。未 init 时该目录为空，兜底静默落空，
    # Guard 以 ImportError 判红而红因指向插件源码（run 41122590599 实证）。
    # sdk-python 为私有仓，相对 URL 经 .netrc 的 GH_TOKEN 解析。
    git -C "$UMB/agent-workload/sdk" submodule update --init --depth 1 -- sdk-python \
        || { echo "::error::sdk sdk-python submodule unavailable, Gate 46 unjudgeable"; exit 1; }
fi

# ecosystem 的第二层子模块（agents/manager/…）承载门禁的直接数据源：
#   Gate 5 工具 schema 双源之一 agents/airymax_agents/base.py，
#   Gate 7 TP-012 物理宿主 manager/schema/plugin-manifest.schema.json。
if [ -d "$UMB/agent-workload/ecosystem" ]; then
    git -C "$UMB/agent-workload/ecosystem" submodule update --init --recursive \
        || { echo "::error::ecosystem nested submodules unavailable, Gate 5/7 unjudgeable"; exit 1; }
fi

# §254a：cupolas 叶子挂点迁出至 products 装配仓，Gate M（R-6 PDP 双 Schema）
# 直接消费 products/cupolas/src/permission/，Compile / CrossRepo / INV-10 /
# LayerBoundary 等十余门也以该树为输入。镜像竞态：products 的 gitlink 先落库、
# cupolas 镜像尚未同步时浅取拿不到钉定 SHA；此前只打 warning，下游十余门各自
# 报「文件不存在」，真实原因被埋在噪声里。重试三次（20s/40s 退避），仍失败即
# fail-fast 报一条可执行错误。
if [ -d "$UMB/agent-workload/products" ]; then
    for attempt in 1 2 3; do
        if git -C "$UMB/agent-workload/products" submodule update --init --recursive; then
            break
        fi
        if [ "$attempt" = 3 ]; then
            echo "::error::products nested submodules unavailable (mirror sync race or missing gitlink)"
            exit 1
        fi
        sleep $((attempt * 20))
    done
    test -f "$UMB/agent-workload/products/cupolas/CMakeLists.txt" \
        || { echo "::error::products/cupolas tree incomplete"; exit 1; }
fi

# 取料溯源只留一份：生效快照由 apply-input-pins.sh 逐仓 sha 断言（HEAD == pin），
# 此处直接回显，不再另造一张「实际 HEAD」表——两表并存时任一处漏改都会让
# 「判的是哪一批」出现两个答案。
cat "$snap"
