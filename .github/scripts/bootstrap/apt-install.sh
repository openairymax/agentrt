#!/usr/bin/env bash
# Copyright (c) 2026 SPHARX Ltd. All Rights Reserved.
#
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# apt 包安装（门禁基础设施单点）。
#
# 背景：apt-update.sh 已为索引刷新加了连接超时与重试，但各 workflow 的
# `apt-get install` 仍是裸调用。runner 到 Ubuntu 镜像的网络抖动时，单条
# 下载连接可无限挂起，整条腿停在「Install build dependencies」直到
# workflow 超时（Build & Test 与 Sanitizers 同一时段同时卡死实证）。
#
# 做法：统一补齐安装期超时、重试与非交互环境；包清单仍由调用方传入，
# 不改变任何腿的安装面。失败原样非零退出，不做静默放行。

set -euo pipefail

exec env DEBIAN_FRONTEND=noninteractive apt-get install \
    -o Acquire::Retries=3 \
    -o Acquire::http::Timeout=30 \
    -o Acquire::https::Timeout=30 \
    "$@"
