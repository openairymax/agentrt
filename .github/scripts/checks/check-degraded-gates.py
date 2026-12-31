#!/usr/bin/env python3
# 降级门禁棘轮：Quality Gates 的 WARNING 集合必须与登记表逐名对齐。
#
# 背景：编排器只把降级门禁汇总成一个计数（`WARNING(S): 2 gate(s) degraded`）。
# 计数看不见名字，也拦不住「2 变 3」——任一门的依赖缺失、环境漂移都会让
# 它悄悄退出判据面，而 run 仍是 success。本判据把「允许降级」变成显式白名单：
# 未登记即判红；已登记但本轮未降级只提示（棘轮可下压）。
#
# 用法：
#   check-degraded-gates.py <gate-log> [allowlist]
#   check-degraded-gates.py --selftest
import os
import re
import sys
import tempfile

ANSI = re.compile(r"\x1b\[[0-9;]*m")
DEGRADED = re.compile(r"\[WARN\]\s+GATE:\s+([A-Za-z0-9_.\-]+)\s+-\s+WARNING")


def parse_degraded(path):
    names = []
    with open(path, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            match = DEGRADED.search(ANSI.sub("", line))
            if match:
                names.append(match.group(1))
    return names


def parse_allow(path):
    names = set()
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            text = line.split("#", 1)[0].strip()
            if text:
                names.add(text)
    return names


def check(log_path, allow_path, quiet=False):
    def say(text):
        if not quiet:
            print(text)

    if not os.path.exists(log_path):
        print(f"::error::gate log missing: {log_path} (degradation unjudgeable)")
        return 1
    if not os.path.exists(allow_path):
        print(f"::error::degraded allowlist missing: {allow_path}")
        return 1
    degraded = parse_degraded(log_path)
    allow = parse_allow(allow_path)
    unregistered = [name for name in degraded if name not in allow]
    for name in unregistered:
        print(f"::error::gate {name} degraded without registration "
              f"(register it in {allow_path} with reason and exit condition)")
    for name in sorted(allow - set(degraded)):
        say(f"note: {name} is registered but not degraded in this run "
            f"(ratchet can shrink once the cause is gone)")
    unique = sorted(set(degraded))
    say("degraded gates: " + (", ".join(unique) or "none"))
    if unique:
        say(f"registered: {len(set(unique) & allow)}/{len(unique)}")
    return 1 if unregistered else 0


def selftest():
    cases = []
    with tempfile.TemporaryDirectory() as tmp:
        log = os.path.join(tmp, "gate.log")
        allow = os.path.join(tmp, "allow.txt")
        with open(allow, "w", encoding="utf-8") as handle:
            handle.write("# 注释与行尾注释都要被忽略\nFanOut  # 三头扇入\n")

        with open(log, "w", encoding="utf-8") as handle:
            handle.write("x [WARN]  GATE: NewGate - WARNING (0s)\n")
        cases.append(("unregistered", check(log, allow, quiet=True), 1))

        with open(log, "w", encoding="utf-8") as handle:
            handle.write("\x1b[33m[WARN]  GATE: FanOut - WARNING (0s)\x1b[0m\n")
        cases.append(("registered", check(log, allow, quiet=True), 0))

        with open(log, "w", encoding="utf-8") as handle:
            handle.write("[OK] GATE: FanOut - PASSED (0s)\n")
        cases.append(("none-degraded", check(log, allow, quiet=True), 0))

        os.remove(log)
        cases.append(("missing-log", check(log, allow, quiet=True), 1))

    bad = 0
    for name, got, want in cases:
        if got != want:
            print(f"selftest FAIL {name}: got {got} want {want}")
            bad += 1
    print(f"selftest: {len(cases) - bad}/{len(cases)} passed")
    return 1 if bad else 0


def main(argv):
    if len(argv) >= 2 and argv[1] == "--selftest":
        return selftest()
    if len(argv) < 2:
        print("usage: check-degraded-gates.py <gate-log> [allowlist]")
        return 2
    allow = argv[2] if len(argv) > 2 else ".github/degraded-gates.txt"
    return check(argv[1], allow)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
