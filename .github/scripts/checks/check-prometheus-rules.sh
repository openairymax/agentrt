#!/usr/bin/env bash
# check-prometheus-rules.sh — 0.1.21 B10-07 Prometheus 规则语法门禁。
# 依赖 sdk docker 取料面（lf-gate-fixture 初始化 sdk/docker 子模块），
# 调用 docker/scripts/check-monitoring.sh 执行 promtool 检查配置与告警规则。

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
DOCKER_MON="$ROOT/agent-workload/sdk/docker/scripts/check-monitoring.sh"
if [[ ! -f "$DOCKER_MON" ]]; then
    DOCKER_MON="$ROOT/../sdk/docker/scripts/check-monitoring.sh"
fi

if [[ ! -f "$DOCKER_MON" ]]; then
    echo "check-prometheus-rules: sdk docker fixture missing" >&2
    exit 2
fi
if ! command -v promtool >/dev/null 2>&1; then
    echo "check-prometheus-rules: promtool missing" >&2
    exit 2
fi

bash "$DOCKER_MON"
