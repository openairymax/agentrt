#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# check-version-drift.sh — 断言安装脚本内嵌的兜底版本与 VERSION 一致
#
# 安装器在「未指定版本且同目录无 VERSION 文件」时使用内嵌兜底版本：
# 单文件分发（curl 下载即用）不携带 VERSION，兜底值就是用户实际装到
# 的版本。主分支推进 VERSION 却漏改兜底值时，单文件安装会静默装回旧
# 版——不报错、不留痕，只在用户侧表现为「装完还是上一版」。判据前移
# 到合并前：两处兜底字面量必须与 VERSION 逐字相等，否则 fail-closed。
#
# 用法: check-version-drift.sh [repo-root] [release-tag]
#   提供 release-tag 时额外断言 tag 与 VERSION 逐字相等（tag↔VERSION 是
#   发行身份 SSoT：env.VERSION 按 tag 求值，包内 VERSION 按文件落地，二者
#   不绑定则制品身份分叉）。
#       check-version-drift.sh --selftest
# 退出: 0 一致 / 1 漂移或字面量缺失 / 2 用法或环境错误
set -uo pipefail

# 反例注入（selftest）：四条判据各给一次判定，缺一即自证失效——
#   V0 两处兜底与 VERSION 齐备            → rc=0（不得误红）
#   V1 install.sh 兜底落后一版            → rc=1 且点名 scripts/install.sh
#   V2 install.ps1 兜底写成动态取值（无字面量）→ rc=1 且点名「未找到兜底版本文面量」
#   V3 发行 tag 与 VERSION 不一致          → rc=1 且点名「tag↔VERSION」
#   V4 npm 发布壳清单与 VERSION 一致/漂移   → 分别 rc=0 / rc=1
# 真树只给得出「一致」一态，无法证明判据对漂移敏感；反向腿由本自证承担，
# 正向腿由流水线的普通调用承担，两腿合起来才是完整证据。
drift_selftest() {
    local sb rc out
    sb="$(mktemp -d "${TMPDIR:-/tmp}/airy-verdrift-st.XXXXXX")"
    trap 'rm -rf "$sb"' EXIT INT TERM
    mkdir -p "$sb/scripts"
    printf '0.9.9\n' >"$sb/VERSION"
    cat >"$sb/scripts/install.sh" <<'EOS'
#!/bin/sh
AIRY_VERSION="${AIRY_VERSION:-v0.9.9}"
printf '%s\n' "$AIRY_VERSION"
EOS
    cat >"$sb/scripts/install.ps1" <<'EOS'
$v = if ($env:AIRY_VERSION) { $env:AIRY_VERSION } else { "v0.9.9" }
EOS

    rc=0
    out="$(bash "$0" "$sb" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        printf 'FAIL check-version-drift selftest V0 齐备却被判红（rc=%s）\n%s\n' "$rc" "$out" >&2
        exit 1
    fi

    sed -i 's/:-v0.9.9/:-v0.9.8/' "$sb/scripts/install.sh"
    rc=0
    out="$(bash "$0" "$sb" 2>&1)" || rc=$?
    if [ "$rc" -ne 1 ] || ! printf '%s' "$out" | grep -q 'scripts/install.sh'; then
        printf 'FAIL check-version-drift selftest V1 兜底落后未判红（rc=%s）\n%s\n' "$rc" "$out" >&2
        exit 1
    fi
    sed -i 's/:-v0.9.8/:-v0.9.9/' "$sb/scripts/install.sh"

    cat >"$sb/scripts/install.ps1" <<'EOS'
$v = $env:AIRY_VERSION ?? "dynamic"
EOS
    rc=0
    out="$(bash "$0" "$sb" 2>&1)" || rc=$?
    if [ "$rc" -ne 1 ] || ! printf '%s' "$out" | grep -q '未找到兜底版本文面量'; then
        printf 'FAIL check-version-drift selftest V2 字面量缺失未判红（rc=%s）\n%s\n' "$rc" "$out" >&2
        exit 1
    fi
    cat >"$sb/scripts/install.ps1" <<'EOS'
$v = if ($env:AIRY_VERSION) { $env:AIRY_VERSION } else { "v0.9.9" }
EOS

    mkdir -p "$sb/packaging/npm"
    cat >"$sb/packaging/npm/package.json" <<'EOS'
{
  "name": "airymaxrt",
  "version": "0.9.9"
}
EOS
    rc=0
    out="$(bash "$0" "$sb" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ]; then
        printf 'FAIL check-version-drift selftest V4 npm 清单齐备却被判红（rc=%s）\n%s\n' "$rc" "$out" >&2
        exit 1
    fi
    sed -i 's/"version": "0.9.9"/"version": "0.9.8"/' "$sb/packaging/npm/package.json"
    rc=0
    out="$(bash "$0" "$sb" 2>&1)" || rc=$?
    if [ "$rc" -ne 1 ] || ! printf '%s' "$out" | grep -q 'packaging/npm/package.json'; then
        printf 'FAIL check-version-drift selftest V4 npm 清单漂移未判红（rc=%s）\n%s\n' "$rc" "$out" >&2
        exit 1
    fi
    sed -i 's/"version": "0.9.8"/"version": "0.9.9"/' "$sb/packaging/npm/package.json"

    rc=0
    out="$(bash "$0" "$sb" v0.9.8 2>&1)" || rc=$?
    if [ "$rc" -ne 1 ] || ! printf '%s' "$out" | grep -q 'tag↔VERSION'; then
        printf 'FAIL check-version-drift selftest V3 tag 不一致未判红（rc=%s）\n%s\n' "$rc" "$out" >&2
        exit 1
    fi
    printf 'PASS check-version-drift selftest 齐备=rc0 / 漂移、缺字面量、npm 清单漂移与 tag 不符均判红\n'
    exit 0
}

[ "${1:-}" = "--selftest" ] && drift_selftest

ROOT=$(CDPATH= cd -- "${1:-$(dirname -- "$0")/../../..}" && pwd)
VER_FILE=""
for _cand in "${AIRY_RT_VERSION_FILE:-}" "$ROOT/VERSION" "$ROOT/../VERSION" "$ROOT/agent-workload/VERSION"; do
    if [ -n "$_cand" ] && [ -f "$_cand" ]; then VER_FILE="$_cand"; break; fi
done
[ -n "$VER_FILE" ] || VER_FILE="$ROOT/../VERSION"
SH_INSTALLER="$ROOT/scripts/install.sh"
PS_INSTALLER="$ROOT/scripts/install.ps1"

die() {
    echo "::error::$*" >&2
    exit 2
}

[ -f "$VER_FILE" ] || die "缺少版本 SSoT: $VER_FILE"
[ -f "$SH_INSTALLER" ] || die "缺少安装器: $SH_INSTALLER"
[ -f "$PS_INSTALLER" ] || die "缺少安装器: $PS_INSTALLER"

version=$(tr -d '[:space:]' < "$VER_FILE")
[ -n "$version" ] || die "VERSION 为空"
want="v$version"

# install.sh 兜底: AIRY_VERSION="${AIRY_VERSION:-vX.Y.Z}"
# 版本串允许预发布后缀（-rcN/-alpha/-beta 等），故字符集含 [A-Za-z0-9.+-]；
# 旧式 v[0-9][0-9.]* 会在 '-' 处截断，使 v0.1.21-rc1 被误判为 v0.1.21。
sh_fallback=$(sed -n 's/.*AIRY_VERSION="\${AIRY_VERSION:-\(v[0-9][0-9.]*[0-9A-Za-z.+-]*\)}".*/\1/p' \
    "$SH_INSTALLER" | head -n 1)
# install.ps1 兜底: else { "vX.Y.Z" }
ps_fallback=$(sed -n 's/.*else { "\(v[0-9][0-9.]*[0-9A-Za-z.+-]*\)" }.*/\1/p' \
    "$PS_INSTALLER" | head -n 1)

rc=0
check() {
    local file="$1" got="$2"

    if [ -z "$got" ]; then
        echo "::error::${file} 未找到兜底版本文面量（应为 ${want}）" >&2
        rc=1
    elif [ "$got" != "$want" ]; then
        echo "::error::${file} 兜底版本 ${got} 与 VERSION 漂移（应为 ${want}）" >&2
        rc=1
    else
        echo "ok: $file 兜底版本 $got 与 VERSION 一致"
    fi
}

check "scripts/install.sh" "$sh_fallback"
check "scripts/install.ps1" "$ps_fallback"

# npm 发布壳清单随 VERSION 发布：版本写死为 0.0.0 时 npm 包身份与制品
# 版本分叉，用户无法从 npm 侧判断装到哪一版。selftest 沙箱无 packaging/
# 目录时跳过；真树存在该目录则清单必须存在且与 VERSION 逐字一致。
NPM_DIR="$ROOT/packaging/npm"
if [ -d "$NPM_DIR" ]; then
    NPM_PKG="$NPM_DIR/package.json"
    if [ ! -f "$NPM_PKG" ]; then
        echo "::error::缺少 npm 包装清单: packaging/npm/package.json" >&2
        rc=1
    else
        npm_ver=$(sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$NPM_PKG" | head -n 1)
        if [ "$npm_ver" != "$version" ]; then
            echo "::error::packaging/npm/package.json 版本 ${npm_ver:-空} 与 VERSION ${version} 漂移" >&2
            rc=1
        else
            echo "ok: packaging/npm/package.json 版本 ${npm_ver} 与 VERSION 一致"
        fi
    fi
fi

# 发行 tag 与 VERSION 绑定（仅当显式传入 tag 时校验）。
tag="${2:-}"
if [ -n "$tag" ]; then
    if [ "$tag" != "$want" ]; then
        echo "::error::发行 tag ${tag} 与 VERSION ${want} 不一致（tag↔VERSION SSoT 断裂）" >&2
        rc=1
    else
        echo "ok: 发行 tag ${tag} 与 VERSION ${want} 一致"
    fi
fi

exit $rc
