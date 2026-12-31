#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# 版本 SSoT 路径解析：物理伞仓布局与 CI 数据集符号链接布局共用候选顺序。
# 返回首个存在的 VERSION；全缺时返回 agentrt 旧路径供调用方报环境缺失。
vss_path() {
    local rt="$1" root="$2" cand
    for cand in "$rt/../VERSION" "$rt/agent-workload/VERSION" \
                "$root/agent-workload/VERSION" "$rt/VERSION"; do
        if [ -f "$cand" ]; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    printf '%s\n' "$rt/VERSION"
}
