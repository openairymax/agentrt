#!/bin/bash
# Gate 53 死信号反查（0.1.21 §45.91）
#
# 判据：设计中有、运行中为空的两类信号必须被点名，而不是等发行自查靠人眼
#   发现——统计字段全仓只有读点没有写点（读到的恒是初值），或头文件里声明的
#   函数在全部 .c 中零词引用（实现再完整也不会被执行）。两类都曾在审计里被
#   当成「已实现」：A2A 的 task 计数与累计时延、cupolas 守卫聚合层初始化。
#
# 口径实现在 src/dead_signal.py（唯一定义）：本脚本只负责定位根与基线，
#   判据写两遍必然分叉。扫描域为 agent-workload 全树（agentrt 七模块 +
#   products 各产品 + ecosystem），排除 tests/ 与 third_party/——测试里赋值/
#   调用只证明「测过」，不证明「接上了」，计入即掩盖本门禁要抓的缺陷。
#
# 既有条目在 g53-dead-signal-baseline.txt 冻结（只许减不许增）；基线外新增
#   即判红。基线重生成须人工复核，并在提交信息给出 RATCHET-JUSTIFY。
# 用法: g53-dead-signal.sh [--report] [--update-baseline] [--selftest]
# 环境变量: G53_ROOT（默认 <伞仓>/agent-workload）/ G53_BASELINE
# 退出码: 0 = 通过/仅报告；1 = 基线外新增死信号；2 = 环境错误
set -uo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="${G53_ROOT:-$(cd "${SCRIPT_DIR}/../../../../.." && pwd)/agent-workload}"
BASELINE="${G53_BASELINE:-${SCRIPT_DIR}/g53-dead-signal-baseline.txt}"
PY="${SCRIPT_DIR}/../src/dead_signal.py"

[ -r "$PY" ] || { echo "g53: 反查实现缺失：${PY}" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "g53: 需要 python3" >&2; exit 2; }

case "${1:-}" in
    --selftest)
        exec python3 "$PY" --selftest
        ;;
    --report)
        exec python3 "$PY" --root "$ROOT"
        ;;
    --update-baseline)
        exec python3 "$PY" --root "$ROOT" --baseline "$BASELINE" --update-baseline
        ;;
esac

[ -d "$ROOT" ] || { echo "g53: 扫描根不存在：${ROOT}" >&2; exit 2; }
[ -r "$BASELINE" ] || { echo "g53: 基线缺失：${BASELINE}" >&2; exit 2; }
exec python3 "$PY" --root "$ROOT" --baseline "$BASELINE" --check
