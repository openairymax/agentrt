#!/bin/bash
# 0.1.21 G6 禁桩门禁（方案 §0.5 G6；铁律「严禁桩函数、桩实现」）
#
# 口径（台账 §0.1；§254a；§254c）：agentrt/ 下 *.c + *.h，排除 tests/；products
#   装配仓中随仓编译的产品壳（cupolas/canary/cognition/gateway-dispatch/
#   language-policy，与 Gate 1 编译锚点同集）按独立根、同一零容忍标准纳入。
#   边界：memoryrovol 为 update=none 商业外供源，CI 不初始化，非本仓可维护；
#   sdk/ecosystem 为模板与示例数据（含脚手架 TODO 文案），非运行时生产码——
#   两者不纳入本门禁，避免把数据字面量冒充桩实现。
# 判据：生产码内零未竟标记——TODO / FIXME / XXX / HACK / STUB（大写约定、
#   词边界）、字面 `(stub)` 肯定式桩标注、与 `#if 0` 死码块，任一命中即
#   FAIL（零容忍，无基线放宽）。`STUB-ALLOW:` 是语义扫描器的显式豁免
#   注解（逐条登记原因与到期版本），不作为裸标记重复计罚。
#   仅匹配大写标记：小写 `xxx` 系文档占位符（如 `builtin:xxx`），非桩标记；
#   注释内的 "not a stub" 等说明性小写用法亦不误伤。小写盲区以字面
#   `(stub)` 括注形回收：该写法是注释中宣告"此为桩"的肯定式标记，
#   实测全树仅此形态为肯定式（否定式 "not a stub" 不含括注，不误伤）。
# 用法: stub-scan-check.sh
# 退出码: 0 = 通过；1 = 存在桩标记；2 = 环境错误（树缺失）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../../../../.." && pwd)"
AGENTRT="${PROJECT_ROOT}/agent-workload/agentrt"
PRODUCTS_ROOT="${PROJECT_ROOT}/agent-workload/products"

MODULES=(atoms commons daemons gateway heapstore protocols tools)
PROD_DIRS=(cupolas canary cognition gateway-dispatch language-policy)

PATTERN='\b(TODO|FIXME|XXX|HACK)\b|(^|[^[:alnum:]_-])STUB([^[:alnum:]_-]|$)|\(stub\)|^[[:space:]]*#[[:space:]]*if[[:space:]]+0([^[:alnum:]_]|$)'

COLOR_RED='\033[0;31m'
COLOR_GREEN='\033[0;32m'
COLOR_CYAN='\033[0;36m'
COLOR_RESET='\033[0m'

log_ok()   { echo -e "${COLOR_GREEN}[OK]${COLOR_RESET}    $*"; }
log_err()  { echo -e "${COLOR_RED}[ERR]${COLOR_RESET}   $*"; }
section()  { echo -e "\n${COLOR_CYAN}═══ $1 ═══${COLOR_RESET}"; }

if [ ! -d "$AGENTRT" ]; then
    log_err "agentrt source tree not found: ${AGENTRT}"
    exit 2
fi

section "0.1.21 G6 stub-scan gate (zero-tolerance: TODO/FIXME/XXX/HACK/STUB, #if 0; agentrt + 5 product shells)"

violations=0
for m in "${MODULES[@]}"; do
    d="$AGENTRT/$m"
    if [ ! -d "$d" ]; then
        log_err "module tree missing: ${d}"
        exit 2
    fi
    hits=$(find "$d" -type f \( -name '*.c' -o -name '*.h' \) \
        | { grep -v '/tests/' || true; } | tr '\n' '\0' \
        | xargs -0 -r grep -InE "$PATTERN" || true)
    if [ -n "$hits" ]; then
        while IFS= read -r line; do
            log_err "$line"
        done <<< "$hits"
        n=$(printf '%s\n' "$hits" | wc -l)
        violations=$((violations + n))
    fi
done

for prod in "${PROD_DIRS[@]}"; do
    pdir="${PRODUCTS_ROOT}/${prod}"
    if [ ! -d "$pdir" ]; then
        log_err "product tree missing: ${pdir}"
        exit 2
    fi
    hits=$(find "$pdir" -type f \( -name '*.c' -o -name '*.h' \) \
        | { grep -v '/tests/' || true; } | tr '\n' '\0' \
        | xargs -0 -r grep -InE "$PATTERN" || true)
    if [ -n "$hits" ]; then
        while IFS= read -r line; do
            log_err "$line"
        done <<< "$hits"
        n=$(printf '%s\n' "$hits" | wc -l)
        violations=$((violations + n))
    fi
done

SEMANTIC_SCAN="${SCRIPT_DIR}/stub-semantic-scan.py"
SEMANTIC_BASE="${SCRIPT_DIR}/stub-semantic-baseline.txt"
if [ ! -f "$SEMANTIC_SCAN" ] || [ ! -f "$SEMANTIC_BASE" ]; then
    log_err "semantic stub scanner or baseline missing"
    exit 2
fi
if ! python3 "$SEMANTIC_SCAN" --selftest >/dev/null; then
    log_err "semantic stub scanner selftest failed"
    violations=$((violations + 1))
fi
if ! python3 "$SEMANTIC_SCAN" --agentrt "$AGENTRT" --products "$PRODUCTS_ROOT" \
        --baseline "$SEMANTIC_BASE"; then
    violations=$((violations + 1))
fi

section "0.1.21 G6 stub-scan gate"
if [ "$violations" -eq 0 ]; then
    log_ok "no unfinished-work markers in production sources"
    log_ok "0.1.21 G6 stub-scan gate PASSED"
    exit 0
else
    log_err "found ${violations} unfinished-work marker(s) — stubs are forbidden"
    log_err "0.1.21 G6 stub-scan gate FAILED"
    exit 1
fi
