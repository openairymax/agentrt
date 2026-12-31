#!/usr/bin/env bash
# Copyright (c) 2026 SPHARX Ltd. All Rights Reserved.
#
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# apt 索引刷新（门禁基础设施单点）。
#
# 背景：runner 镜像会预置若干第三方 apt 源（packages.microsoft.com、
# azure-cli、docker 等），本仓任何作业都不从它们安装任何包。这些源一旦
# 拒绝服务（run 48909727031 实证：packages.microsoft.com 返回 403），
# `apt-get update` 整体退出 100——门禁因与本仓无关的外部源抖动判红，
# 红因指向提交而根因在镜像。
#
# 做法：刷新前把「非 Ubuntu 官方源」的清单隔离，再带重试刷新；隔离不
# 影响本仓安装面（build-essential/cmake/库全部来自 archive.ubuntu.com）。
# 刷新最终仍失败则原样非零退出——失败面收敛到真会用到的源，不做静默放行。

set -uo pipefail

quarantine() {
    local f
    for f in /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
        [ -e "$f" ] || continue
        if ! grep -qE 'ubuntu\.com|canonical\.com' "$f" 2>/dev/null; then
            sudo mv "$f" "$f.disabled-by-gate" || return 1
            echo "quarantined apt source: $f"
        fi
    done
}

refresh() {
    sudo apt-get update -o Acquire::Retries=3 -o Acquire::http::Timeout=30
}

if refresh; then
    exit 0
fi

echo "apt update failed; quarantining non-Ubuntu sources and retrying once" >&2
quarantine || true

if refresh; then
    exit 0
fi

echo "apt update still failing with Ubuntu sources only" >&2
exit 1
