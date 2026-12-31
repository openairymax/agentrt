#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# 在 CI 容器内挑选可达的 focal 镜像并完成 apt update。
#
# 2026-12-01 实证：GitHub 托管 runner 上 archive.ubuntu.com 与
# security.ubuntu.com 的 80 端口全 IP 连接超时，Release 的 riscv64 与
# x86-32 TUI 腿各因此 rc=100、无包可装。runner 本身位于 Azure，故先试
# azure.archive.ubuntu.com（同源全镜像，pocket 齐全），不可达再回落官方
# archive；两者皆失败则非零退出，由调用腿 fail-closed。
#
# 镜像只换主机名，发行版与 pocket 口径不变。
#
# 用法: apt-mirror-focal.sh [--install pkg...]
#   --install 之后的参数会交给 apt-get install（--no-install-recommends）。
#   无论是否安装，函数返回 0 都表示 apt update 已成功。
set -uo pipefail

SRC=/etc/apt/sources.list

if [ ! -f "$SRC" ]; then
    echo "::error::apt-mirror-focal: $SRC 不存在（非 deb822 源的镜像？）" >&2
    exit 1
fi

cp "$SRC" /tmp/sources.list.orig

MIRROR_OK=0
for MIRROR in http://azure.archive.ubuntu.com/ubuntu \
              http://archive.ubuntu.com/ubuntu; do
    sed "s|http://archive.ubuntu.com/ubuntu|$MIRROR|g; s|http://security.ubuntu.com/ubuntu|$MIRROR|g" \
        /tmp/sources.list.orig > "$SRC"
    if apt-get -o Acquire::Retries=2 update -qq; then
        echo "::notice::apt mirror in use: $MIRROR"
        MIRROR_OK=1
        break
    fi
    echo "::warning::apt update failed via $MIRROR, trying next mirror"
done

if [ "$MIRROR_OK" != 1 ]; then
    echo "::error::no reachable focal apt mirror (azure + archive both failed)"
    exit 1
fi

if [ "${1:-}" = "--install" ]; then
    shift
    [ "$#" -gt 0 ] || { echo "apt-mirror-focal: --install 需要包名" >&2; exit 2; }
    apt-get -o Acquire::Retries=3 install -y -qq --no-install-recommends "$@"
fi
