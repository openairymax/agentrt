#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
# 固定版本安装 gitleaks（B0-03），版本与 SHA256 双固定。
set -euo pipefail
VERSION="8.30.1"
SHA256="551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb"
PREFIX="${GITLEAKS_INSTALL_PREFIX:-/usr/local/bin}"
if command -v gitleaks >/dev/null 2>&1 && [ "$(gitleaks version 2>/dev/null)" = "$VERSION" ]; then
    echo "gitleaks ${VERSION} already installed"
    exit 0
fi
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
url="https://github.com/gitleaks/gitleaks/releases/download/v${VERSION}/gitleaks_${VERSION}_linux_x64.tar.gz"
curl -fsSL --retry 3 -o "$tmp/gitleaks.tar.gz" "$url"
echo "${SHA256}  ${tmp}/gitleaks.tar.gz" | sha256sum -c -
tar -xzf "$tmp/gitleaks.tar.gz" -C "$tmp" gitleaks
inst="install"
if [ ! -w "$PREFIX" ]; then
    sudo mkdir -p "$PREFIX"
    inst="sudo install"
fi
$inst -m 0755 "$tmp/gitleaks" "${PREFIX}/gitleaks"
"${PREFIX}/gitleaks" version
