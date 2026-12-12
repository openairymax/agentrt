#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
#
# 测试可失败门禁（D-06）：断言失败必须能让进程以非零状态退出。
#
# 为什么需要这条：ctest 只读退出码。一个测试单元如果 `main` 恒 `return 0`，
# 且其断言宏只打印不致命，那么断言失败时进程照样 0 退出——红被记成绿，
# 且这种绿没有任何信号（日志里有 FAIL 字样，判定里没有）。历史复核里
# 「假绿灯」就是这个形态，靠逐函数阅读才证伪，没有任何判据承担。
#
# 判据（可证伪，两档）：
#   1. `main` 存在非字面量 0 的 return，或
#   2. `main` 调用了本单元内「致命」的断言宏/函数。
# 「致命」按闭包求：宏体含 assert(/abort(/exit(/cmocka_run_group_tests/
# CU_basic_run_tests 或非字面量 0 的 return 即致命；调用致命宏的宏也致命。
# 只打印的宏（printf + return;）不是致命，正是本门禁要抓的形态。
# 例外：`main` 只打印 SKIP 且不调用任何测试函数（平台不适用的空桩），
# 不计违例——它没有可失败的断言，也没有伪装成测试执行。
# 基准（`bench*`）不做断言，天然不在判据内。
#
# 用法：
#   scripts/gate_test_fatal.sh [repo-root]
#   scripts/gate_test_fatal.sh selftest
# 退出：0 通过 / 1 有违例 / 2 用法或环境错误

set -uo pipefail

ROOT="$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MODE="run"
case "${1:-}" in
    selftest) MODE="selftest" ;;
    "") ;;
    *) ROOT="$1" ;;
esac

# 存量基线（D-06）：以下测试单元在登记当日「main 无法报告失败」——断言只打印、
# main 恒 0 退出，ctest 会把失败记成绿。这是**债务清单，不是豁免清单**：
# 新增违例一律判红；清单内只放行并点名，改完即从此列表删除。
# 基线内嵌在本文件而非独立数据文件，理由是「基线即判据标定」——缩短基线
# 必须随判据一起评审，独立文件会让它变成可顺手改动的旁路。
# 键的形态与检出无关：叶仓检出取相对本仓根，伞仓检出取相对上级根。
FATAL_KNOWN="
daemons/tool_d/tests/test_net_guard.c
daemons/tool_d/tests/test_web_search.c
gateway/tests/test_sse_slice.c
products/cupolas/tests/integration/test_cupolas_integration.c
products/cupolas/tests/stress/test_stress_concurrent.c
products/memoryrovol/tests/test_storage_api.c
"
export FATAL_KNOWN

# 反例注入：五种形态各判一次，缺一即自证失效——
#   T1 断言宏只打印、main 恒 0        → 判红并点名该文件
#   T2 main 以失败计数决定退出码      → 放行
#   T3 宏经两层转调最终 abort（闭包） → 放行
#   T4 只打印 SKIP 的空桩 main        → 放行
#   T5 bench 前缀文件恒 0             → 放行（不做断言，不在判据内）
fatal_selftest() {
    local sb rc out
    sb="$(mktemp -d "${TMPDIR:-/tmp}/airy-testfatal-st.XXXXXX")"
    trap 'rm -rf "$sb"' EXIT INT TERM
    mkdir -p "$sb/agentrt/tests"
    cat >"$sb/agentrt/tests/test_blind.c" <<'EOS'
#include <stdio.h>
#define CHECK(c) do { if (!(c)) { printf("FAIL\n"); } } while (0)
int main(void) { CHECK(1 == 2); printf("all passed\n"); return 0; }
EOS
    cat >"$sb/agentrt/tests/test_ok.c" <<'EOS'
#include <stdio.h>
static int fails;
#define CHECK(c) do { if (!(c)) { printf("FAIL\n"); fails++; } } while (0)
int main(void) { CHECK(1 == 2); return fails ? 1 : 0; }
EOS
    cat >"$sb/agentrt/tests/test_chain.c" <<'EOS'
#include <stdlib.h>
#define DIE(msg) abort()
#define CHECK(c) do { if (!(c)) DIE("x"); } while (0)
int main(void) { CHECK(0); return 0; }
EOS
    cat >"$sb/agentrt/tests/test_skip.c" <<'EOS'
#include <stdio.h>
int main(void) { printf("SKIP: platform not applicable\n"); return 0; }
EOS
    cat >"$sb/agentrt/tests/bench_thing.c" <<'EOS'
#include <stdio.h>
int main(void) { printf("bench\n"); return 0; }
EOS

    rc=0
    out="$(bash "$0" "$sb" 2>&1)" || rc=$?
    if [ "$rc" -ne 1 ] || ! printf '%s' "$out" | grep -q 'test_blind.c'; then
        printf 'FAIL gate:test-fatal selftest T1 只打印的断言未被判红（rc=%s）\n%s\n' "$rc" "$out" >&2
        exit 1
    fi
    if printf '%s' "$out" | grep -q 'test_ok.c\|test_chain.c\|test_skip.c\|bench_thing.c'; then
        printf 'FAIL gate:test-fatal selftest 误红合规形态\n%s\n' "$out" >&2
        exit 1
    fi
    # T6 基线：把同一违例放到基线里已登记的键上，必须放行并点名「已登记存量」。
    # 存量收敛期若基线不放行，整条流水线常红，门禁随即被绕过；若基线不点名，
    # 存量就成了隐形豁免。这里不复用外部文件，也不给环境变量开旁路。
    mkdir -p "$sb/daemons/tool_d/tests"
    cp "$sb/agentrt/tests/test_blind.c" "$sb/daemons/tool_d/tests/test_net_guard.c"
    rm "$sb/agentrt/tests/test_blind.c"
    rc=0
    out="$(bash "$0" "$sb" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ] || ! printf '%s' "$out" | grep -q '已登记存量'; then
        printf 'FAIL gate:test-fatal selftest T6 基线登记未放行（rc=%s）\n%s\n' "$rc" "$out" >&2
        exit 1
    fi
    printf 'PASS gate:test-fatal selftest 只打印判红 / 计数退出与闭包致命与 SKIP 与 bench 放行 / 基线登记放行\n'
    exit 0
}

[ "$MODE" = "selftest" ] && fatal_selftest

exec python3 - "$ROOT" <<'PY'
import os
import pathlib
import re
import sys

MAIN = re.compile(r'\bint\s+main\s*\([^)]*\)\s*\{')
DEF = re.compile(r'^\s*#\s*define\s+([A-Za-z_][A-Za-z0-9_]*)')
IDENT = re.compile(r'\b([A-Za-z_][A-Za-z0-9_]*)\b')
FATAL_TOP = re.compile(r'\b(assert\s*\(|abort\s*\(|exit\s*\(|_Exit\s*\(|'
                       r'cmocka_run_group_tests|CU_basic_run_tests|longjmp\s*\()')
NONZERO_RET = re.compile(r'\breturn\s+(?!0\s*;|EXIT_SUCCESS\s*;)[^;]+;')
SKIP = re.compile(r'\bSKIP\b')
TESTCALL = re.compile(r'\b(test_|check_|expect_|verify_)')


def main_body(text, start):
    """从 main 的左花括号起按深度取函数体；取不到返回 None。"""
    depth = 0
    for i in range(start, len(text)):
        if text[i] == '{':
            depth += 1
        elif text[i] == '}':
            depth -= 1
            if depth == 0:
                return text[start + 1:i]
    return None


def macros(text):
    """展开续行后收集本单元的宏名 → 宏体集合。"""
    out = {}
    lines = text.splitlines()
    i = 0
    while i < len(lines):
        m = DEF.match(lines[i])
        if not m:
            i += 1
            continue
        body = lines[i]
        while body.rstrip().endswith('\\') and i + 1 < len(lines):
            i += 1
            body += '\n' + lines[i]
        out.setdefault(m.group(1), []).append(body.split(m.group(1), 1)[1])
        i += 1
    return out


def fatal_macros(defs):
    """宏闭包：返回能致命的宏名集合。"""
    fatal = set()
    changed = True
    while changed:
        changed = False
        for name, bodies in defs.items():
            if name in fatal:
                continue
            for body in bodies:
                if FATAL_TOP.search(body) or NONZERO_RET.search(body) or \
                        (set(IDENT.findall(body)) & fatal):
                    fatal.add(name)
                    changed = True
                    break
    return fatal


def judge(path, text):
    defs = macros(text)
    fatal = fatal_macros(defs)
    # 单元内任何位置的致命构造都算：断言写在被测函数里同样能让进程非零退出，
    # 只判 main 会把 assert 风格的测试全判成违例（实测 75 处里大半属此类）。
    # 宏定义体先剔除，避免「宏里写了 assert 字符串」被当成真断言。
    stripped = re.sub(r'^[ \t]*#[ \t]*define[^\n]*(\n[ \t]*\\[^\n]*)*', '',
                      text, flags=re.M)
    tu_fatal = bool(FATAL_TOP.search(stripped))
    bad = []
    for m in MAIN.finditer(text):
        body = main_body(text, m.end() - 1)
        if body is None:
            continue
        ids = set(IDENT.findall(body))
        if tu_fatal or NONZERO_RET.search(body) or FATAL_TOP.search(body) or (ids & fatal):
            continue
        if SKIP.search(body) and not TESTCALL.search(body):
            continue
        bad.append(path)
    return bad


def collect(root):
    # 判据范围：本仓全部测试单元；伞仓形态下若同级存在 products/ecosystem
    # 一并纳入（同一门禁在伞仓与叶仓两种检出下语义一致）。
    bases = [root]
    for sib in ('products', 'ecosystem'):
        cand = root.parent / sib
        if cand.is_dir():
            bases.append(cand)
    bad = []
    checked = 0
    for base in bases:
        for path in sorted(base.rglob('test_*.c')):
            if 'tests' not in path.parts and path.parent.name != 'tests':
                continue
            text = path.read_text(errors='ignore')
            checked += 1
            bad.extend(judge(path, text))
    return checked, bad


def run(root):
    root = pathlib.Path(root)
    baseline = {ln.strip() for ln in os.environ.get('FATAL_KNOWN', '').splitlines()
                if ln.strip() and not ln.lstrip().startswith('#')}
    checked, bad = collect(root)
    if checked == 0:
        print('::error::gate:test-fatal 未找到任何测试单元（路径口径失效）', file=sys.stderr)
        return 2
    def rel(p):
        # 基线键按「路径后缀」匹配，不依赖检出形态。首版用 relative_to 取相对
        # 路径，在 CI 的嵌套检出（.../agent-workload/{agentrt,products}）下
        # 有两个 product 单元算不出与基线相同的键，被当成新增而误红；后缀匹配
        # 让同一键在叶仓、伞仓、任意 work 目录下都成立。
        posix = pathlib.Path(p).as_posix()
        for item in sorted(baseline, key=len, reverse=True):
            if posix.endswith('/' + item) or posix == item:
                return item
        for base in (root, root.parent):
            try:
                return str(pathlib.Path(p).relative_to(base))
            except ValueError:
                continue
        return str(p)
    new = [p for p in bad if rel(p) not in baseline]
    known = [p for p in bad if rel(p) in baseline]
    for path in known:
        print(f'known gate:test-fatal {rel(path)}：已登记存量（须改为可失败）')
    for path in new:
        print(f'::error::{path}: main 无法报告失败（恒 0 退出且断言不致命）——'
              f'失败会被 ctest 记成绿；改为以失败计数决定退出码，或让断言致命',
              file=sys.stderr)
    stale = baseline - {rel(p) for p in bad}
    for item in sorted(stale):
        print(f'note gate:test-fatal 基线项已不存在（可收敛）：{item}')
    if new:
        print(f'gate:test-fatal 新增违例 {len(new)} 处（扫描 {checked} 个测试单元，'
              f'存量 {len(known)}）', file=sys.stderr)
        return 1
    print(f'PASS gate:test-fatal {checked} 个测试单元；存量登记 {len(known)} 处，'
          f'无新增（基线内嵌于本脚本 FATAL_KNOWN）')
    return 0


sys.exit(run(sys.argv[1]))
PY
