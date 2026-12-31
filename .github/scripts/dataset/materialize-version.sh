#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# materialize-version.sh — 为 agentrt 独立检出补齐伞仓版本真源
#
# 版本 SSoT 已迁至 agent-workload/VERSION。本地伞仓布局下 agentrt 的父目录
# 即伞仓根，构建脚本直接从 ../VERSION 解析；CI 独立检出 agentrt 时在
# agent-workload/ 下物化兄弟仓，本脚本按 lf-gate-fixture 单点 pin 补齐
# agent-workload/VERSION，保持与钉定快照同源。缺失即 fail-closed。
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
cd "$root"

for cand in "${AIRY_RT_VERSION_FILE:-}" "$root/../VERSION" "$root/agent-workload/VERSION" "$root/VERSION"; do
    if [ -n "$cand" ] && [ -f "$cand" ]; then
        echo "version: using existing SSoT at $cand"
        exit 0
    fi
done

fixture="$root/.github/actions/lf-gate-fixture/action.yml"
pin="${AIRY_AGENT_WORKLOAD_SHA:-}"
if [ -z "$pin" ] && [ -f "$fixture" ]; then
    pin="$(awk '
        $0 ~ /^  agent_workload_sha:/ { f = 1; next }
        f && /^  [^ ]/ { exit }
        f && /^    default:/ { sub(/^ *default: */, ""); gsub(/["'\'' ]/, ""); print; exit }
    ' "$fixture")"
fi
case "$pin" in
    ''|*[!0-9a-f]*) echo "::error::materialize-version: invalid agent_workload_sha pin '${pin}'" >&2; exit 1 ;;
esac
[ "${#pin}" -ge 40 ] || { echo "::error::materialize-version: pin too short: ${pin}" >&2; exit 1; }

url="https://raw.githubusercontent.com/openairymax/agent-workload/${pin}/VERSION"
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
if [ -n "${GH_TOKEN:-}" ]; then
    curl -fsSL --retry 3 -H "Authorization: Bearer ${GH_TOKEN}" -o "$tmp" "$url"
else
    curl -fsSL --retry 3 -o "$tmp" "$url"
fi
ver="$(tr -d ' \r\n' < "$tmp")"
if ! printf '%s' "$ver" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+'; then
    echo "::error::materialize-version: invalid VERSION content '${ver}'" >&2
    exit 1
fi
mkdir -p "$root/agent-workload"
mv -f "$tmp" "$root/agent-workload/VERSION"
printf '%s\n' "$ver" > "$root/agent-workload/VERSION"
echo "version: materialized agent-workload/VERSION=${ver} from ${pin:0:7}"
