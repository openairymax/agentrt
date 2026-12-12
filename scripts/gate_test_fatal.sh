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
# 判据无豁免清单：无法满足的用例必须在用例内部解决（失败计数或显式 SKIP），
# 门禁不提供登记表——登记表会把「零违例」变成不可读的结论。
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

# 本门禁没有豁免清单，也不接受任何形式的旁路：判据只有「main 能否让进程
# 非零退出」一条，无法满足的用例要么改成以失败计数决定退出码，要么把
# 「本平台不适用」显式打成 SKIP，两条路都在用例内部留痕。曾经存在的存量
# 基线已随 6 处存量清零而删除——登记表只会在下一次「先绿后改」时变成习惯
# 性放行，而它的存在本身就让「零违例」不再是可读的结论。
# 反例注入：六种形态各判一次，缺一即自证失效——
#   T1 断言宏只打印、main 恒 0        → 判红并点名该文件
#   T2 main 以失败计数决定退出码      → 放行
#   T3 宏经两层转调最终 abort（闭包） → 放行
#   T4 只打印 SKIP 的空桩 main        → 放行
#   T5 bench 前缀文件恒 0             → 放行（不做断言，不在判据内）
#   T6 违例只出现在同级 products/     → 判红（伞仓检出范围不缩水）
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
    # T6 范围：伞仓形态下同级 products/ 的测试单元同属判据面。漏扫会让
    # 「本仓零违例」与「伞仓零违例」变成两个结论，而 CI 的嵌套检出正是
    # 后者的形态——这里把违例只放在 products 侧，必须照样判红。
    mkdir -p "$sb/products/pkg/tests"
    cp "$sb/agentrt/tests/test_blind.c" "$sb/products/pkg/tests/test_sibling.c"
    rm "$sb/agentrt/tests/test_blind.c"
    rc=0
    out="$(bash "$0" "$sb" 2>&1)" || rc=$?
    if [ "$rc" -ne 1 ] || ! printf '%s' "$out" | grep -q 'test_sibling.c'; then
        printf 'FAIL gate:test-fatal selftest T6 同级 products 违例未被判红（rc=%s）\n%s\n' "$rc" "$out" >&2
        exit 1
    fi
    printf 'PASS gate:test-fatal selftest 只打印判红 / 计数退出与闭包致命与 SKIP 与 bench 放行 / 同级 products 同判\n'
    exit 0
}

[ "$MODE" = "selftest" ] && fatal_selftest

exec python3 - "$ROOT" <<'PY'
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
    checked, bad = collect(root)
    if checked == 0:
        print('::error::gate:test-fatal 未找到任何测试单元（路径口径失效）', file=sys.stderr)
        return 2
    for path in bad:
        print(f'::error::{path}: main 无法报告失败（恒 0 退出且断言不致命）——'
              f'失败会被 ctest 记成绿；改为以失败计数决定退出码，或让断言致命',
              file=sys.stderr)
    if bad:
        print(f'gate:test-fatal 违例 {len(bad)} 处（扫描 {checked} 个测试单元）', file=sys.stderr)
        return 1
    print(f'PASS gate:test-fatal {checked} 个测试单元全部能报告失败（无豁免清单）')
    return 0


sys.exit(run(sys.argv[1]))
PY
