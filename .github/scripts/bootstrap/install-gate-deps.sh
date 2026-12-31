#!/bin/bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# 门禁依赖的唯一安装实现（quality-gate 与 chain-gate 共用）
#
# Gate 1（编译）所需的 C 工具链与依赖库；Gate 6（圈复杂度）需 lizard。
# Gate 3（安全扫描）：gitleaks 与 cppcheck 是硬依赖，缺失时门禁判红
# （secret-scan.sh / check-quality.sh 均 exit 2），故在此随门禁环境安装；
# trivy 仍为可选外部工具。
# Gate 46（生态四模块契约）在 runner 侧执行 ecosystem 四守卫，硬依赖
#   PyYAML（prompts 注册表）、pytest（markets/skills）、aiohttp 与
#   pytest-asyncio（skills 的异步用例）；一律显式安装——依赖缺失时
#   Gate 46 fail-closed 判红，不做 skip。
#
# 两处调用点各写一份 apt 列表，会让「哪套依赖才算门禁环境」出现两个答案：
# 新增一门依赖某库时只改一处，另一处的判红便与被判的树无关。故单点实现。
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

sudo bash "$here/apt-update.sh"
sudo apt-get install -y --no-install-recommends \
    build-essential cmake ninja-build \
    libsqlite3-dev libcjson-dev libcurl4-openssl-dev \
    libssl-dev zlib1g-dev libzstd-dev \
    libmicrohttpd-dev libwebsockets-dev libevent-dev \
    python3 python3-pip python3-yaml python3-pytest \
    python3-pytest-asyncio python3-aiohttp cppcheck
python3 -m pip install --quiet 'lizard==1.23.0'
bash "$here/install-gitleaks.sh"

# 门禁工具版本是判据的一部分：发行版镜像换包时不得静默漂移。
CPPCHECK_VERSION="2.13.0"
actual_cppcheck="$(cppcheck --version | awk '{print $2}')"
if [ "$actual_cppcheck" != "$CPPCHECK_VERSION" ]; then
    echo "::error::cppcheck ${actual_cppcheck} != pinned ${CPPCHECK_VERSION}"
    exit 1
fi
