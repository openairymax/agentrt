#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""测试活性门禁（B0-35）：用例不得空转，恒真断言必须被点名。

判据：
  1. 使用 RUN_TEST/TEST_RUN/TEST_CASE 注册约定的 C 测试源，必须至少
     注册一个用例；只有 main 没有注册调用即判红（0 用例假通过）。
  2. 测试中的 assert(1 == 1)、ASSERT_TRUE(true) 等恒真断言列入周报
     清单（SUSPICIOUS），不静默通过。
  3. 「0 输出/无汇总行」由 run-ctest.sh 的 report_pass 判红，本脚本
     负责静态源面，两者合起来覆盖「空转」的两种形态。

用法: test-liveness-check.py [repo-root]
      test-liveness-check.py --selftest
退出: 0 通过（可带 SUSPICIOUS 清单）/ 1 存在空转测试 / 2 环境错误
"""
import pathlib
import re
import sys
import tempfile

SKIP_DIRS = {".git", "build", "third_party", "vendor", "node_modules"}
CASE_CALL = re.compile(r"\b(?:RUN_TEST|TEST_RUN|TEST_CASE)\s*\(")
HARNESS = re.compile(r'#include\s+[<"][^">]*test_macros\.h[">]')
TAUTOLOGY = re.compile(
    r"\b(?:assert|TEST_ASSERT|TEST_ASSERT_TRUE|ASSERT_TRUE|EXPECT_TRUE|AIRY_ASSERT)"
    r"\s*\(\s*(?:1\s*==\s*1|true)\b")


def iter_tests(root):
    for path in sorted(root.rglob("*.c")):
        if any(part in SKIP_DIRS for part in path.parts):
            continue
        if path.name.startswith("test_"):
            yield path


def scan(root):
    empty, suspicious = [], []
    for path in iter_tests(root):
        try:
            text = path.read_text(encoding="utf-8", errors="ignore")
        except OSError as exc:
            print(f"::error::读取测试失败 {path}: {exc}", file=sys.stderr)
            return None, None
        if HARNESS.search(text) and not CASE_CALL.search(text):
            empty.append(path)
        for lineno, line in enumerate(text.splitlines(), 1):
            if TAUTOLOGY.search(line):
                suspicious.append(f"{path.relative_to(root)}:{lineno}")
    return empty, suspicious


def main(argv):
    root = pathlib.Path(argv[1] if len(argv) > 1 else ".").resolve()
    if not root.is_dir():
        print(f"::error::测试根不存在: {root}", file=sys.stderr)
        return 2
    empty, suspicious = scan(root)
    if empty is None:
        return 2
    for path in suspicious:
        print(f"SUSPICIOUS 恒真断言（入周报）: {path}")
    if empty:
        for path in empty:
            print(f"::error::测试源 {path} 使用注册约定但 0 用例注册", file=sys.stderr)
        return 1
    print(f"PASS test-liveness: empty=0 suspicious={len(suspicious)}")
    return 0


def selftest():
    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        good = root / "test_good.c"
        good.write_text('#include "test_macros.h"\nint main(void){ RUN_TEST(a); }\n',
                        encoding="utf-8")
        rc = main(["x", str(root)])
        if rc != 0:
            print("FAIL selftest 合规基线被判红", file=sys.stderr)
            return 1
        good.write_text('#include "test_macros.h"\nint main(void){ return 0; }\n',
                        encoding="utf-8")
        rc = main(["x", str(root)])
        if rc != 1:
            print(f"FAIL selftest 0 用例未判红（rc={rc}）", file=sys.stderr)
            return 1
        good.write_text('#include "test_macros.h"\nint main(void){ RUN_TEST(a); '
                        'assert(1 == 1); }\n', encoding="utf-8")
        rc = main(["x", str(root)])
        if rc != 0:
            print("FAIL selftest 恒真断言不应致红（只入周报）", file=sys.stderr)
            return 1
    print("PASS test-liveness selftest")
    return 0


if __name__ == "__main__":
    sys.exit(selftest() if "--selftest" in sys.argv else main(sys.argv))
