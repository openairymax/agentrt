#!/bin/bash
# 0.1.21 G24 文件行数硬门禁（用户铁律：单文件 SLOC < 500，按原始行数从严）
#
# 口径（台账 §0.1；§254a；§254c；§45.58）：agentrt/ 七模块（atoms commons
#   daemons gateway heapstore protocols tools）＋ agent-workload/products/
#   下全部产品子树（cupolas 自 §254c 起作为独立根纳入本门禁；cognition /
#   gateway-dispatch / language-policy / canary 为 products 仓内目录；
#   memoryrovol 为 update=none 的闭源子模块）＋ agent-workload/ecosystem
#   下的 *.c + *.h，排除 tests/ 与 third_party/。
#   前二者（tests/ 为用例、third_party/ 为上游客供）非本仓可维护代码，不适用
#   本仓可读性上限（G24 的立意是"单文件在生产码中可被一次通读"）。
#   §45.58 补洞：此前扫描域只有 agentrt 七模块 + cupolas，products 其余产品
#   子树与 ecosystem 的超限文件全部无门禁（实测 cognition 11 件、ecosystem
#   5 件、gateway-dispatch 2 件、language-policy 1 件、memoryrovol 17 件），
#   "门禁在而判据不在"。现按 products/ 动态枚举子目录，新增产品自动纳入。
# 判据：单文件行数 ≤ FILE_MAX_LINES（thresholds.conf，500）即 PASS。超限文件须入基线（既有债务），基线外新增
#   超限文件即 FAIL——fail-closed 阻断新债，既有债务随 L4/L5 拆分收敛。
# 基线：g24-file-length-baseline.txt，键为「根键/相对路径」：agentrt 模块以
#   模块名为根键（atoms/…），产品与生态树以 products/<名>、ecosystem 为根键；
#   收敛后以 --update-baseline 重生成（消失即视为拆分成效）。
# 定向模式：--root <key>=<dir> 可重复，只扫给定根而基线键空间不变。用于
#   源码不在本门禁数据集内的腿复用同一判据与同一基线（memory-l3-l4 作业把
#   memoryrovol 物化在 agent-workload/memoryrovol，以
#   --root products/memoryrovol=<dir> 纳入 G24）。
# 用法: file-length-check.sh [--update-baseline] [--root <key>=<dir>]...
# 退出码: 0 = 通过；1 = 存在基线外超限文件；2 = 环境错误（树/基线缺失）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../../../../.." && pwd)"
AW_ROOT="${PROJECT_ROOT}/agent-workload"
AGENTRT="${AW_ROOT}/agentrt"
PRODUCTS="${AW_ROOT}/products"
BASELINE="$SCRIPT_DIR/g24-file-length-baseline.txt"

# 阈值唯一权威源：thresholds.conf；缺失即环境错误（fail-closed，不内联兜底）
# shellcheck source=../thresholds.conf
source "$SCRIPT_DIR/../thresholds.conf"
MAX_LINES="${FILE_MAX_LINES:?thresholds.conf 缺少 FILE_MAX_LINES}"
MODULES=(atoms commons daemons gateway heapstore protocols tools)

COLOR_RED='\033[0;31m'
COLOR_GREEN='\033[0;32m'
COLOR_CYAN='\033[0;36m'
COLOR_YELLOW='\033[0;33m'
COLOR_RESET='\033[0m'

log_info() { echo -e "${COLOR_CYAN}[INFO]${COLOR_RESET}  $*"; }
log_ok()   { echo -e "${COLOR_GREEN}[OK]${COLOR_RESET}    $*"; }
log_warn() { echo -e "${COLOR_YELLOW}[WARN]${COLOR_RESET}  $*"; }
log_err()  { echo -e "${COLOR_RED}[ERR]${COLOR_RESET}   $*"; }
section()  { echo -e "\n${COLOR_CYAN}═══ $1 ═══${COLOR_RESET}"; }

UPDATE_BASELINE=0
declare -a ROOT_KEYS=() ROOT_DIRS=()

while [ "$#" -gt 0 ]; do
    case "$1" in
        --update-baseline)
            UPDATE_BASELINE=1
            shift
            ;;
        --root)
            [ "$#" -ge 2 ] || { log_err "--root 需要 <key>=<dir>"; exit 2; }
            spec="$2"
            shift 2
            key="${spec%%=*}"
            dir="${spec#*=}"
            if [ "$key" = "$spec" ] || [ -z "$key" ] || [ -z "$dir" ]; then
                log_err "--root 语法为 <key>=<dir>: ${spec}"
                exit 2
            fi
            [ -d "$dir" ] || { log_err "--root 目标不是目录: ${dir}"; exit 2; }
            ROOT_KEYS+=("$key")
            ROOT_DIRS+=("$(cd "$dir" && pwd)")
            ;;
        *)
            log_err "未知参数: $1"
            exit 2
            ;;
    esac
done

# 默认扫描域：agentrt 七模块 + products/ 全部子目录 + ecosystem。
# 任一必扫树缺席即环境错误（fail-closed：数据集不完整不得静默放行）。
if [ "${#ROOT_KEYS[@]}" -eq 0 ]; then
    [ -d "$AGENTRT" ] || { log_err "agentrt source tree not found: ${AGENTRT}"; exit 2; }
    [ -d "$PRODUCTS" ] || { log_err "products tree not found: ${PRODUCTS}"; exit 2; }
    [ -d "$AW_ROOT/ecosystem" ] || { log_err "ecosystem tree not found: ${AW_ROOT}/ecosystem"; exit 2; }
    for m in "${MODULES[@]}"; do
        [ -d "$AGENTRT/$m" ] || { log_err "module tree missing: ${AGENTRT}/${m}"; exit 2; }
        ROOT_KEYS+=("$m")
        ROOT_DIRS+=("$AGENTRT/$m")
    done
    for d in "$PRODUCTS"/*/; do
        [ -d "$d" ] || continue
        d="${d%/}"
        ROOT_KEYS+=("products/$(basename "$d")")
        ROOT_DIRS+=("$d")
    done
    ROOT_KEYS+=("ecosystem")
    ROOT_DIRS+=("$AW_ROOT/ecosystem")
fi

# 输出 "<根键>/<相对路径> <行数>"，仅含超限文件
over_limit() {
    local dir="$1" key="$2"
    find "$dir" -type f \( -name '*.c' -o -name '*.h' \) \
        | { grep -v '/tests/' || true; } \
        | { grep -v '/third_party/' || true; } \
        | tr '\n' '\0' | xargs -0 -r wc -l 2>/dev/null \
        | awk -v max="$MAX_LINES" -v root="${dir}/" -v key="$key" '
            $2 == "total" { next }
            {
                n = $1; p = $2;
                if (index(p, root) == 1) p = substr(p, length(root) + 1);
                if (n > max) printf "%s/%s %d\n", key, p, n;
            }' || true
}

scan_over_limit() {
    local i
    for i in "${!ROOT_DIRS[@]}"; do
        over_limit "${ROOT_DIRS[$i]}" "${ROOT_KEYS[$i]}"
    done
}

TMP_CUR="$(mktemp)"
trap 'rm -f "$TMP_CUR"' EXIT
scan_over_limit | sort > "$TMP_CUR"

if [ "$UPDATE_BASELINE" -eq 1 ]; then
    awk '{ print $1 }' "$TMP_CUR" | sort -u > "$BASELINE"
    log_info "基线已更新：$(wc -l < "$BASELINE") 个超限文件（g24-file-length-baseline.txt）"
    exit 0
fi

section "0.1.21 G24 file-length gate (ceiling: ${MAX_LINES} lines/file, tests/ + third_party/ excluded)"

if [ ! -f "$BASELINE" ]; then
    log_err "baseline not found: ${BASELINE} (run --update-baseline to seed)"
    exit 2
fi

# 基线键 -> 本次数据集内的实际文件（根键前缀最长匹配）
resolve_key() {
    local key="$1" i best=-1 best_len=0
    for i in "${!ROOT_KEYS[@]}"; do
        local k="${ROOT_KEYS[$i]}"
        case "$key" in
            "$k"/*)
                if [ "${#k}" -gt "$best_len" ]; then
                    best="$i"
                    best_len="${#k}"
                fi
                ;;
        esac
    done
    [ "$best" -ge 0 ] || return 1
    local k="${ROOT_KEYS[$best]}"
    echo "${ROOT_DIRS[$best]}/${key#"$k"/}"
}

new_count=0
known_count=0
TMP_NEW="$(mktemp)"
trap 'rm -f "$TMP_CUR" "$TMP_NEW"' EXIT

while read -r path lines; do
    [ -n "$path" ] || continue
    if grep -qxF "$path" "$BASELINE"; then
        known_count=$((known_count + 1))
        log_warn "baseline debt (${lines} lines): ${path}"
    else
        new_count=$((new_count + 1))
        echo "  ${path} (${lines} lines)" >> "$TMP_NEW"
    fi
done < "$TMP_CUR"

# 台账中已不再超限且仍在本数据集内的路径 = 本批次拆分成效；
# 文件不在数据集（如闭源子模块未物化）不计入收敛，避免假成效。
TMP_CURP="$(mktemp)"
trap 'rm -f "$TMP_CUR" "$TMP_NEW" "$TMP_CURP"' EXIT
awk '{ print $1 }' "$TMP_CUR" | sort -u > "$TMP_CURP"
shrunk=0
while IFS= read -r base_path; do
    [ -n "$base_path" ] || continue
    if grep -qxF "$base_path" "$TMP_CURP"; then
        continue
    fi
    real="$(resolve_key "$base_path")" || continue
    [ -f "$real" ] || continue
    shrunk=$((shrunk + 1))
done < "$BASELINE"

section "0.1.21 G24 file-length gate"

if [ "$new_count" -gt 0 ]; then
    log_err "新增超限文件 ${new_count} 个（基线外，须拆分或更新台账）："
    cat "$TMP_NEW"
    log_err "0.1.21 G24 file-length gate FAILED"
    exit 1
fi

log_ok "无新增超限文件（现存台账债务 ${known_count} 项）"
if [ "$shrunk" -gt 0 ]; then
    log_warn "台账较基线已收敛 ${shrunk} 项（拆分批次后请运行 --update-baseline）"
fi
log_ok "0.1.21 G24 file-length gate PASSED"
exit 0
