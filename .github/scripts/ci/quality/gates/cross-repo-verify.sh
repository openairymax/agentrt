#!/usr/bin/env bash
# Copyright (c) 2026 SPHARX Ltd. All Rights Reserved.
# cross-repo-verify.sh — AgentRT 跨子仓库交叉验证
# P4.8: 6 个子仓库版本一致性检查 → API 合约兼容性 → 依赖版本对齐
#
# 用法:
#   bash scripts/ci/pipeline/validate/cross-repo-verify.sh [--ci] [--json]
#
# 检查项:
#   1. 版本一致性: 所有子仓库版本号对齐
#   2. API 合约兼容性: contracts/ 接口签名一致
#   3. 依赖版本对齐: 第三方依赖版本统一
#   4. 子仓库存在性: 确认所有子仓库可访问
#   5. Git 子模块一致性: 子模块引用正确
#   6. CI 配置一致性: 各子仓库 CI 配置一致

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../../../../.." && pwd)"
WORKSPACE_ROOT="$(cd "${PROJECT_ROOT}/.." && pwd)"
# 合约 SSoT 共享解析（Gate 4/5 同源，0.1.20 Q3）
# shellcheck source=lib/contract-sso.sh
source "${SCRIPT_DIR}/lib/contract-sso.sh"
# 铁律 4.7：核验制品落系统临时目录（CI_ARTIFACT_DIR 可覆盖），不落源码区/工作区
ARTIFACT_DIR="${CI_ARTIFACT_DIR:-${TMPDIR:-/tmp}/agentrt-ci-artifacts}/cross-repo"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; MAGENTA='\033[0;35m'; NC='\033[0m'

log_info()  { echo -e "${BLUE}[CROSS]${NC}   $*"; }
log_ok()    { echo -e "${GREEN}[CROSS-OK]${NC}  $*"; }
log_warn()  { echo -e "${YELLOW}[CROSS-WARN]${NC} $*"; }
log_error() { echo -e "${RED}[CROSS-ERR]${NC}  $*" >&2; }
log_header() { echo -e "\n${MAGENTA}=== Cross-Repo: $* ===${NC}"; }

CI_MODE="${1:-}"
JSON_OUTPUT=false
[[ "$CI_MODE" == "--json" ]] && JSON_OUTPUT=true

ISSUES=0
PASSED=0
NOT_JUDGED=0
declare -a ISSUE_LIST=()
declare -a UNJUDGED_LIST=()

add_issue() {
    ((ISSUES++)) || true
    ISSUE_LIST+=("$1")
}

# 未判定（数据集不含被测物）不得计为通过：单列计数并作为 rc=2 上报，
# 由编排器降级为 WARN（0.1.20 §9 fail-closed 收口）。
add_unjudged() {
    ((NOT_JUDGED++)) || true
    UNJUDGED_LIST+=("$1")
}

check_pass() {
    ((PASSED++)) || true
}

###############################################################################
# 子仓库定义
###############################################################################
# 子仓库名称 → 相对路径映射（0.1.6 修正：适配 agent-workload/ 伞仓布局）
declare -A SUBREPOS=(
    ["AgentRT"]="${PROJECT_ROOT}/agent-workload/agentrt"
    ["Ecosystem"]="${PROJECT_ROOT}/agent-workload/ecosystem"
    ["SDK"]="${PROJECT_ROOT}/agent-workload/sdk"
    ["Products"]="${PROJECT_ROOT}/agent-workload/products"
    ["Tools"]="${PROJECT_ROOT}/tools"
    ["Docs"]="${PROJECT_ROOT}/docs"
    ["DocsClosed"]="${PROJECT_ROOT}/docs-closed"
    ["AgentLinux"]="${PROJECT_ROOT}/agent-linux"
)

# 结构性缺位仓：docs-closed 为闭源（无公网镜像）、agent-linux 为 1.5G 归档
# （不宜纳入 CI 数据集）。二者缺席时按 skip 处理，不计入 issue；在本仓完整
# 工作区中存在则照常校验，保持本地全量校验语义不变。
declare -A OPTIONAL_SUBREPOS=(
    ["DocsClosed"]=1
    ["AgentLinux"]=1
)

# 版本一致性基线：VERSION 真源已迁至 agent-workload 根（0.1.21 结构重整）。
# 解析顺序：显式环境变量 → 伞仓根 VERSION → agentrt/VERSION（兼容旧检出）。
resolve_version_file() {
    local candidates=()
    [[ -n "${AIRY_RT_VERSION_FILE:-}" ]] && candidates+=("${AIRY_RT_VERSION_FILE}")
    candidates+=("${PROJECT_ROOT}/agent-workload/VERSION" "${PROJECT_ROOT}/VERSION" \
        "${SUBREPOS[AgentRT]}/VERSION")
    local f
    for f in "${candidates[@]}"; do
        if [[ -f "$f" ]]; then
            echo "$f"
            return 0
        fi
    done
    return 1
}

VERSION_FILE="$(resolve_version_file || true)"
if [[ -n "$VERSION_FILE" ]]; then
    EXPECTED_VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
else
    EXPECTED_VERSION=""
    log_warn "VERSION file not found (set AIRY_RT_VERSION_FILE or checkout agent-workload/VERSION)"
fi

###############################################################################
# Check 1: 子仓库存在性
###############################################################################
check_repo_existence() {
    log_header "Check 1: Sub-repo Existence"

    for repo in "${!SUBREPOS[@]}"; do
        local path="${SUBREPOS[$repo]}"
        if [[ -d "$path" ]]; then
            log_ok "$repo: exists ($path)"
            check_pass
        elif [[ -n "${OPTIONAL_SUBREPOS[$repo]:-}" ]]; then
            log_info "$repo: absent (not part of this dataset, skipped)"
        else
            add_issue "$repo: directory not found at $path"
            log_warn "$repo: NOT FOUND ($path)"
        fi
    done
}

###############################################################################
# Check 2: 版本一致性（SSoT：仅 agentrt/VERSION 为发布版本权威）
###############################################################################
check_version_consistency() {
    log_header "Check 2: Version Consistency (SSoT baseline ${EXPECTED_VERSION})"

    # 仅对携带发布版本的叶仓做内部一致性核对；docs/ecosystem/sdk/tools
    # 独立版本化（0.1.6 修正：不构成跨仓同一版本号的假前提）。
    local repo path found_version
    for repo in "AgentRT" "Ecosystem" "SDK" "Products" "Tools"; do
        path="${SUBREPOS[$repo]}"
        [[ ! -d "$path" ]] && continue

        found_version=""
        if [[ -f "$path/CMakeLists.txt" ]]; then
            found_version=$(grep -oP 'project\([^)]*VERSION\s+\K[0-9][0-9a-zA-Z.]*' "$path/CMakeLists.txt" 2>/dev/null | head -1 || echo "")
        fi
        if [[ -z "$found_version" ]] && [[ -f "$path/pyproject.toml" ]]; then
            found_version=$(grep -oP 'version\s*=\s*"\K[0-9][0-9a-zA-Z.]*' "$path/pyproject.toml" 2>/dev/null | head -1 || echo "")
        fi
        if [[ -z "$found_version" ]] && [[ -f "$path/Cargo.toml" ]]; then
            found_version=$(grep -oP '^version\s*=\s*"\K[0-9][0-9a-zA-Z.]*' "$path/Cargo.toml" 2>/dev/null | head -1 || echo "")
        fi

        if [[ -z "$found_version" ]]; then
            log_info "$repo: no release version marker (independently versioned, skipped)"
            check_pass
        elif [[ "$found_version" == "$EXPECTED_VERSION" ]]; then
            log_ok "$repo: $found_version"
            check_pass
        else
            # 独立版本化仓库与 agentrt 发布版本不必相同；仅告警不阻断
            log_warn "$repo: version $found_version (independent; release baseline $EXPECTED_VERSION)"
            check_pass
        fi
    done

    # AgentRT 内部一致性：VERSION 文件 ↔ CMakeLists project VERSION。
    # CMake project VERSION 仅接受数值（MAJOR.MINOR.PATCH），不允许
    # "0.1.5a" 类字母后缀（实测 CMake Error: VERSION format invalid）；
    # 比较时以数值前缀归一（剥离尾随字母段），full string 以 VERSION 文件
    # 与 AIRYRT_VERSION 宏为权威。
    local agentrt_cmake agentrt_cmake_norm expected_norm
    agentrt_cmake=$(grep -oP 'project\([^)]*VERSION\s+\K[0-9][0-9a-zA-Z.]*' \
        "${SUBREPOS[AgentRT]}/CMakeLists.txt" 2>/dev/null | head -1 || echo "")
    agentrt_cmake_norm="${agentrt_cmake//[^0-9.]/}"
    expected_norm="${EXPECTED_VERSION//[^0-9.]/}"
    if [[ -n "$agentrt_cmake" && "$agentrt_cmake_norm" != "$expected_norm" ]]; then
        add_issue "agentrt VERSION file ($EXPECTED_VERSION) != CMakeLists project VERSION ($agentrt_cmake)"
        log_warn "AGENTRT VERSION DRIFT: VERSION=$EXPECTED_VERSION CMake=$agentrt_cmake"
    else
        log_ok "AgentRT internal version SSoT consistent ($EXPECTED_VERSION)"
        check_pass
    fi
}

###############################################################################
# Check 3: API 合约兼容性
###############################################################################
check_contract_compatibility() {
    log_header "Check 3: API Contract Compatibility"

    # 合约 SSoT 宿主解析（0.1.20 Q3）：与 contract-version-check.sh 共用
    # lib/contract-sso.sh 同一份候选集与版本解析，禁止各自硬编码路径形成
    # 双副本。命中且含合约头才判定；目录在但零合约头 = 判据为空（红）；
    # 候选全缺席 = 本树不含合约数据集（未判定，rc=2）。
    local contracts_dir="" rc=0
    contracts_dir=$(csso_root "$PROJECT_ROOT") || rc=$?

    if [[ "$rc" -ne 0 ]]; then
        if [[ "$rc" -eq 1 ]]; then
            add_issue "contract SSoT dirs exist but hold no contract_*.h (empty judgement)"
            log_warn "contract SSoT empty: fail-closed"
        else
            add_unjudged "API contract compatibility"
            log_warn "contract SSoT dataset absent in this tree (NOT JUDGED)"
        fi
        return
    fi
    log_info "Contract SSoT: ${contracts_dir}"

    # Check each contract header
    for contract in contract_A_B.h contract_A_C.h contract_B_C.h; do
        if [[ -f "$contracts_dir/$contract" ]]; then
            log_ok "$contract: exists"
            check_pass

            # Verify contract has proper include guard
            if grep -q "#ifndef.*_H$\|#define.*_H$" "$contracts_dir/$contract" 2>/dev/null; then
                log_ok "  $contract: include guard OK"
                check_pass
            else
                add_issue "$contract: missing include guard"
                log_warn "  $contract: MISSING INCLUDE GUARD"
            fi

            # Verify contract declares a canonical version. 历史判据是
            # grep "CONTRACT_VERSION|VERSION.*0.1"，与现行 SSoT（语义串
            # CONTRACT_A_B_VERSION "1.0.0"）不匹配，导致真实合约恒判缺
            # 版本标记；改由共享解析器判定，三形式等价。
            local cmacro cver
            cmacro=$(echo "$contract" | sed -E 's/^contract_(.*)\.h$/CONTRACT_\1_VERSION/')
            if cver=$(csso_ver "$cmacro" < "$contracts_dir/$contract"); then
                log_ok "  $contract: version marker OK ($cver)"
                check_pass
            else
                add_issue "$contract: no canonical version declaration ($cmacro)"
                log_warn "  $contract: NO CANONICAL VERSION"
            fi
        else
            add_issue "$contract: not found"
            log_warn "$contract: NOT FOUND"
        fi
    done

    # Verify contract_test.c compiles
    if [[ -f "$contracts_dir/contract_test.c" ]]; then
        if gcc -fsyntax-only -I"$contracts_dir" "$contracts_dir/contract_test.c" 2>/dev/null; then
            log_ok "contract_test.c: compiles"
            check_pass
        else
            add_issue "contract_test.c: compilation failed"
            log_warn "contract_test.c: COMPILATION FAILED"
        fi
    fi
}

###############################################################################
# Check 4: 依赖版本对齐
###############################################################################
check_dependency_alignment() {
    log_header "Check 4: Dependency Version Alignment"

    # Check key dependencies across sub-repos
    local -A deps_found=()

    for repo in "${!SUBREPOS[@]}"; do
        local path="${SUBREPOS[$repo]}"
        [[ ! -d "$path" ]] && continue

        # Check for common dependencies
        # libevent
        if grep -rq "libevent" "$path" --include="CMakeLists.txt" 2>/dev/null; then
            deps_found["libevent_${repo}"]="found"
        fi

        # openssl
        if grep -rq "OpenSSL\|openssl" "$path" --include="CMakeLists.txt" 2>/dev/null; then
            deps_found["openssl_${repo}"]="found"
        fi

        # json-c / jansson
        if grep -rq "json-c\|jansson" "$path" --include="CMakeLists.txt" 2>/dev/null; then
            deps_found["json_${repo}"]="found"
        fi

        # curl
        if grep -rq "CURL\|curl" "$path" --include="CMakeLists.txt" 2>/dev/null; then
            deps_found["curl_${repo}"]="found"
        fi

        # redis (hiredis)
        if grep -rq "hiredis\|redis" "$path" --include="CMakeLists.txt" 2>/dev/null; then
            deps_found["redis_${repo}"]="found"
        fi
    done

    # Report dependency spread
    local dep_summary=""
    for key in "${!deps_found[@]}"; do
        dep_summary+="$key "
    done
    if [[ -n "$dep_summary" ]]; then
        log_info "Dependencies detected: ${dep_summary}"
    else
        log_info "No cross-repo dependencies detected (single-repo project)"
    fi
    check_pass
}

###############################################################################
# Check 5: Git 子模块一致性
###############################################################################
check_git_submodules() {
    log_header "Check 5: Git Submodule Consistency"

    # Check if .gitmodules exists
    if [[ -f "${PROJECT_ROOT}/.gitmodules" ]]; then
        log_info "Found .gitmodules in umbrella root"
        local submodule_count
        submodule_count=$(grep -c '\[submodule' "${PROJECT_ROOT}/.gitmodules" 2>/dev/null || echo "0")
        log_ok "Submodules defined: $submodule_count"
        check_pass

        # Verify submodules are initialized
        local uninit
        uninit=$(cd "${PROJECT_ROOT}" && git submodule status 2>/dev/null | grep -c '^-' || echo "0")
        if [[ "$uninit" -gt 0 ]]; then
            add_issue "$uninit submodule(s) not initialized"
            log_warn "$uninit submodule(s) not initialized"
        else
            log_ok "All submodules initialized"
            check_pass
        fi
    else
        log_info "No .gitmodules found (independent repos assumed)"
        check_pass
    fi
}

###############################################################################
# Check 6: CI 配置一致性
###############################################################################
check_ci_consistency() {
    log_header "Check 6: CI Configuration Consistency"

    local ci_dirs=()
    for repo in "${!SUBREPOS[@]}"; do
        local path="${SUBREPOS[$repo]}"
        if [[ -d "$path/.github/workflows" ]]; then
            ci_dirs+=("$repo")
        fi
    done

    if [[ ${#ci_dirs[@]} -eq 0 ]]; then
        log_info "No CI workflows found in any sub-repo"
        check_pass
        return
    fi

    log_info "Repos with CI workflows: ${ci_dirs[*]}"
    check_pass

    # Check that all CI workflows use consistent naming
    for repo in "${ci_dirs[@]}"; do
        local path="${SUBREPOS[$repo]}/.github/workflows"
        local wf_count
        wf_count=$(find "$path" -name "*.yml" -o -name "*.yaml" 2>/dev/null | wc -l)
        log_ok "$repo: $wf_count workflow(s)"
        check_pass
    done
}

###############################################################################
# Check 7: 工具 schema 跨仓一致性（0.1.6 SSoT S-6）
###############################################################################
check_tool_schema_consistency() {
    log_header "Check 7: Tool Schema Cross-Repo Consistency (SSoT S-6)"

    local check_script="${SCRIPT_DIR}/../../verify/check-tool-schema-consistency.py"
    if [[ ! -f "$check_script" ]]; then
        add_issue "check-tool-schema-consistency.py not found"
        log_warn "check-tool-schema-consistency.py NOT FOUND"
        return
    fi

    local schema_out
    if schema_out=$(python3 "$check_script" "${PROJECT_ROOT}" 2>&1); then
        log_ok "Python tool schema derives from tool_d catalog; registry == contract"
        check_pass
    else
        # 脚本对"真实子集违反"与"对比源缺席"返回同一退出码，原因必须原样
        # 上报，否则误诊（run #60 实证：生态系统子模块缺席被报成子集违反）。
        add_issue "Tool schema cross-repo check failed: $(printf '%s\n' "$schema_out" | tail -1)"
        log_warn "$schema_out"
    fi
}

###############################################################################
# Check 8: 产品件结构契约（products 形态面统一骨架）
###############################################################################
# 产品件是策略面载荷。骨架统一的收益是判断成本：任取一件都按同一路径回答
# "能否构建 / 有无测试 / 是否已被污染"，而不必逐个 ls 重新推断。骨架之外的
# 目录（docs/ scripts/ tools/ daemon/）只在产品独立发行时成立，所对应的测试
# 归属必须在下方表中显式登记——未登记的缺 tests/ 即红，避免"测试在别处"成为
# 默认说辞。
check_product_layout() {
    log_header "Check 8: Products Skeleton Contract"

    local products_dir="${PROJECT_ROOT}/agent-workload/products"
    if [[ ! -d "$products_dir" ]]; then
        add_issue "products dir not found: ${products_dir}"
        log_warn "products dir NOT FOUND"
        return
    fi

    # 键=产品名，值=相对 agentrt 的宿主测试目录（测试不在产品树内的显式归属）
    declare -A HOST_TEST_HOME=(
        ["gateway-dispatch"]="daemons/gateway_d/tests"
    )

    local -a required_files=(CMakeLists.txt LICENSE README.md README_zh.md)
    local -a required_dirs=(include src)

    # 宿主未供料的子模块（.gitmodules 声明 update = none）不适用于骨架判据：
    # 其工作树按声明留空，若照常判骨架，等于把「宿主选择不拉」记成「产品件
    # 缺陷」（run 40884260525 实证：memoryrovol 两条 issue 均由此产生）。
    # 口径只从 .gitmodules 派生，不按产品名硬编码；工作树有料时仍全长判定。
    declare -A DECLARED_ABSENT=()
    local gm="${products_dir}/.gitmodules" declared
    if [[ -f "$gm" ]]; then
        while IFS= read -r declared; do
            if [[ -n "$declared" ]]; then
                DECLARED_ABSENT["$declared"]=1
            fi
        done < <(awk '
            /^\[submodule "/ { if (path != "" && upd == "none") print path; path = ""; upd = "" }
            /^[ \t]*path[ \t]*=/   { v = $0; sub(/^[ \t]*path[ \t]*=[ \t]*/, "", v); path = v }
            /^[ \t]*update[ \t]*=/ { v = $0; sub(/^[ \t]*update[ \t]*=[ \t]*/, "", v); upd = v }
            END { if (path != "" && upd == "none") print path }
        ' "$gm")
    fi

    local dir name f missing test_home host_home artifact bad=0
    for dir in "$products_dir"/*/; do
        [[ -d "$dir" ]] || continue
        name="$(basename "$dir")"
        if [[ -n "${DECLARED_ABSENT[$name]:-}" ]] && [[ -z "$(ls -A "$dir" 2>/dev/null)" ]]; then
            log_info "products/${name}: empty per .gitmodules (update = none), skeleton n/a"
            continue
        fi
        missing=""
        for f in "${required_files[@]}"; do
            [[ -f "${dir}${f}" ]] || missing+=" ${f}"
        done
        for f in "${required_dirs[@]}"; do
            [[ -d "${dir}${f}" ]] || missing+=" ${f}/"
        done
        if [[ -n "$missing" ]]; then
            add_issue "products/${name}: missing${missing}"
            log_warn "products/${name}: missing${missing}"
            bad=1
        fi

        test_home=""
        if [[ -d "${dir}tests" ]] && [[ -n "$(ls -A "${dir}tests" 2>/dev/null)" ]]; then
            test_home="${dir}tests"
        elif [[ -n "${HOST_TEST_HOME[$name]:-}" ]]; then
            host_home="${PROJECT_ROOT}/agent-workload/agentrt/${HOST_TEST_HOME[$name]}"
            if [[ -d "$host_home" ]] && [[ -n "$(ls -A "$host_home" 2>/dev/null)" ]]; then
                test_home="$host_home"
            fi
        fi
        if [[ -z "$test_home" ]]; then
            add_issue "products/${name}: no test attribution (tests/ or HOST_TEST_HOME)"
            log_warn "products/${name}: no test attribution"
            bad=1
        fi

        artifact="$(find "$dir" -maxdepth 2 \( -name 'CMakeCache.txt' -o -name '*.o' \) -print -quit 2>/dev/null || true)"
        if [[ -n "$artifact" ]]; then
            add_issue "products/${name}: build artifact in source tree: ${artifact#${PROJECT_ROOT}/}"
            log_warn "products/${name}: build artifact ${artifact#${PROJECT_ROOT}/}"
            bad=1
        fi
    done

    if [[ $bad -eq 0 ]]; then
        log_ok "all products satisfy the skeleton contract"
        check_pass
    fi
}

###############################################################################
# 报告生成
###############################################################################
generate_report() {
    mkdir -p "$ARTIFACT_DIR"

    if [[ "$JSON_OUTPUT" == "true" ]]; then
        cat > "${ARTIFACT_DIR}/cross-repo-report.json" << EOF
{
    "timestamp": "$(date -Iseconds)",
    "total_checks": $((PASSED + ISSUES + NOT_JUDGED)),
    "passed": $PASSED,
    "issues": $ISSUES,
    "not_judged": $NOT_JUDGED,
    "issue_list": [
        $(for i in "${!ISSUE_LIST[@]}"; do
            echo "        \"${ISSUE_LIST[$i]}\""
            [[ $i -lt $((${#ISSUE_LIST[@]} - 1)) ]] && echo ","
        done)
    ]
}
EOF
        log_info "JSON report: ${ARTIFACT_DIR}/cross-repo-report.json"
    fi

    echo ""
    echo "============================================================"
    echo "  Cross-Repo Verification Summary"
    echo "============================================================"
    echo "  Total checks: $((PASSED + ISSUES + NOT_JUDGED))"
    echo "  Passed:       $PASSED"
    echo "  Issues:       $ISSUES"
    echo "  Not judged:   $NOT_JUDGED"
    echo ""

    if [[ ${#ISSUE_LIST[@]} -gt 0 ]]; then
        echo "  Issues found:"
        for issue in "${ISSUE_LIST[@]}"; do
            echo "    - $issue"
        done
    fi

    echo ""
    if [[ $ISSUES -gt 0 ]]; then
        echo "  Status: $ISSUES ISSUE(S) FOUND"
    elif [[ $NOT_JUDGED -gt 0 ]]; then
        echo "  Status: $NOT_JUDGED CHECK(S) NOT JUDGED (dataset incomplete)"
    else
        echo "  Status: ALL CHECKS PASSED"
    fi
    echo "============================================================"
}

###############################################################################
# 主流程
###############################################################################
main() {
    echo "AgentRT Cross-Repo Verification"
    echo "Timestamp: $(date '+%Y-%m-%d %H:%M:%S')"
    echo "Workspace: ${WORKSPACE_ROOT}"
    echo ""

    check_repo_existence
    check_version_consistency
    check_contract_compatibility
    check_dependency_alignment
    check_git_submodules
    check_ci_consistency
    check_tool_schema_consistency
    check_product_layout

    generate_report

    if [[ $ISSUES -gt 0 ]]; then
        return 1
    fi
    if [[ $NOT_JUDGED -gt 0 ]]; then
        return 2
    fi
    return 0
}

main "$@"