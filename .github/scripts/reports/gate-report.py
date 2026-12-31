#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""门禁日志解析器：把编排器的输出折成可复核的三份形态。

为什么需要它：判据只存在于一份几十万行的 ANSI 日志里——判红时靠 grep 提名字，
判绿时完整日志根本不归档。于是三件事做不到：
  1. 回看「上周这门是不是也在红」，artifact 只留失败轮，14 天即过期；
  2. 识别抖动：同一棵树两次判红/判绿，日志一比才知道，没人会去比；
  3. 发现退场：某门从 PASSED 变成不出现（被从编排器里删掉或改了名），
     汇总只少一个数字，看不出少了谁。
本脚本把「每一门的名字、结论、耗时」抽成 JSON 与 markdown 表，作为随 run
归档的稳定证据；annotation 复用同一套解析，避免 workflow 里再写一份 grep
判据——两份判据迟早会给出互相矛盾的结论（r91 取证时即遇到：作业日志提示
五门判红，artifact 里却只有一门 FAILED）。

解析口径：
  * 门结论行形如 `[OK]    GATE: <名字> - PASSED (1.2s)`（WARN/ERR 同形）；
  * 取料漂移会整轮复跑，同名门取最后一次出现，出现次数另记为 attempts；
  * 「门名」按行首 `GATE:` 之后到 ` - ` 之前原样保留，不猜测、不改写；
  * 每门连同它结论前的最后几行输出一并摘出（evidence）。判红与降级之所以
    无从复核，根因是编排器每条门禁的明细只留在 /tmp/quality-gate.log，而
    workflow 判绿时只 tail 出一段、失败时才上传整份，于是「WARNING」三个字
    成为唯一线索——哪一处越限、缺了哪个工具，全部随日志消失。

用法：
  gate-report.py --log <日志> [--json <out>] [--markdown <out|->] [--annotate]
  gate-report.py --selftest
退出：0 表示解析成功（结论由 --annotate/--json 承载）；2 表示日志缺失。
"""

import argparse
import contextlib
import datetime
import io
import json
import re
import sys
import tempfile

ANSI = re.compile(r"\x1b\[[0-9;]*m")
GATE = re.compile(r"^\s*\[(OK|WARN|ERR)\]\s+GATE:\s*(.+?)\s+-\s+"
                  r"(PASSED|WARNING|FAILED)\s+\(\s*([0-9.]+)s\s*\)")
COUNTS = re.compile(r"^\s*(Passed|Failed|Warnings|Skipped):\s+(\d+)")
HEADER = re.compile(r"^\s*═")
STRICT = "WARN/SKIP TREATED AS FAILURE"
DEGRADED = "Passed with warnings"

STATUS = {"OK": "passed", "WARN": "warning", "ERR": "failed"}
ICON = {"passed": "✅", "warning": "⚠️", "failed": "❌"}

# 结论前留几行：够看清「哪一处越限 / 缺哪个工具」，又不至于把整段门禁
# 输出搬进 JSON（56 门 × 全段 = artifact 与 annotation 都会被噪声淹没）。
EVIDENCE_KEEP = 5
EVIDENCE_MAX = 240


def evidence(line):
    """把一行输出收成可归档的理由行：去首尾空白、超长截断、结构性行剔除。"""
    text = line.strip()
    if len(text) > EVIDENCE_MAX:
        text = text[:EVIDENCE_MAX - 1] + "…"
    return text


def parse(text):
    """返回 (按名字去重后的门清单, 汇总计数, 是否严格模式)。"""
    gates = {}
    counts = {}
    strict = False
    recent = []
    for raw in text.splitlines():
        line = ANSI.sub("", raw)
        if STRICT in line:
            strict = True
        hit = GATE.match(line)
        if hit:
            name = hit.group(2)
            entry = gates.setdefault(name, {"name": name, "attempts": 0})
            entry.update({"status": STATUS[hit.group(1)],
                          "seconds": float(hit.group(4))})
            entry["attempts"] += 1
            # 复跑时后一轮的理由覆盖前一轮：留下的是最终结论的成因。
            entry["evidence"] = list(recent)
            recent.clear()
            continue
        hit = COUNTS.match(line)
        if hit:
            counts[hit.group(1).lower()] = int(hit.group(2))
            continue
        if not line.strip() or HEADER.match(line):
            continue
        recent.append(evidence(line))
        del recent[:-EVIDENCE_KEEP]
    return [gates[name] for name in gates], counts, strict


def order(gates):
    """判红优先、其次警告、再次按耗时降序：视图第一屏就是该看的。"""
    rank = {"failed": 0, "warning": 1, "passed": 2}
    return sorted(gates, key=lambda g: (rank[g["status"]], -g["seconds"]))


def build_report(gates, counts, strict, source):
    tally = {"passed": 0, "warning": 0, "failed": 0}
    for gate in gates:
        tally[gate["status"]] += 1
    return {
        "schema": "agentrt.gate-report/1",
        "generated_at": datetime.datetime.now(datetime.timezone.utc)
        .replace(microsecond=0).isoformat(),
        "source": source,
        "strict": strict,
        "counts": tally,
        "declared": counts,
        "gates": order(gates),
    }


def markdown(report):
    out = ["## Quality gate report", ""]
    head = ("**{failed} failed / {warning} warning / {passed} passed**"
            .format(**report["counts"]))
    out += [head, ""]
    if report["strict"]:
        out += ["> 严格模式：WARN/SKIP 按失败计。", ""]
    out += ["| 结论 | 门 | 耗时(s) | 轮次 |", "| --- | --- | --- | --- |"]
    for gate in report["gates"]:
        out.append("| {icon} {status} | {name} | {seconds:.1f} | {attempts} |"
                   .format(icon=ICON[gate["status"]], status=gate["status"],
                           name=gate["name"], seconds=gate["seconds"],
                           attempts=gate["attempts"]))
    out.append("")
    out += reasons(report)
    return "\n".join(out)


def reasons(report):
    """判红与降级的成因单列：表格只回答「哪门红了」，这里回答「因为什么」。"""
    shown = [gate for gate in report["gates"]
             if gate["status"] != "passed" and gate.get("evidence")]
    if not shown:
        return []
    out = ["### 未达成的门及成因", ""]
    for gate in shown:
        out.append("**{0} {1}**（{2}，{3:.1f}s）".format(
            ICON[gate["status"]], gate["name"], gate["status"], gate["seconds"]))
        out.append("")
        out += ["- `" + line.replace("`", "'") + "`" for line in gate["evidence"]]
        out.append("")
    return out


def annotate(report):
    """把判红与降级提为 annotation：它们散落在完整日志各处，是取证第一入口。"""
    for gate in report["gates"]:
        if gate["status"] == "failed":
            level, verdict = "error", "FAILED"
        elif gate["status"] == "warning":
            level, verdict = "warning", "WARNING"
        else:
            continue
        # annotation 是判红时的第一入口，只给「哪门红了」而不给成因，取证
        # 还得回一份可能已过期的日志——成因直接挂在同一条消息后面。
        tail = gate.get("evidence") or []
        why = "：{0}".format(tail[-1]) if tail else ""
        print("::{0}::GATE {1} {2} ({3:.1f}s){4}".format(
            level, gate["name"], verdict, gate["seconds"], why))
    if report["strict"]:
        print("::error::strict mode: WARN/SKIP treated as failure")


def missing(report):
    """声明计数与解析结果不一致即报警：门名改过、行格式变了都会落到这里。"""
    declared = report["declared"]
    for key in ("failed", "warning", "passed"):
        if key in declared and declared[key] != report["counts"][key]:
            print("::warning::gate-report: declared {0}={1} but parsed {2}"
                  .format(key, declared[key], report["counts"][key]))


def run(args):
    try:
        with open(args.log, encoding="utf-8", errors="replace") as handle:
            text = handle.read()
    except OSError as exc:
        print("gate-report: 日志不可读：{0}".format(exc), file=sys.stderr)
        return 2
    gates, counts, strict = parse(text)
    report = build_report(gates, counts, strict, args.log)
    if args.annotate:
        annotate(report)
        missing(report)
    if args.json:
        with open(args.json, "w", encoding="utf-8") as handle:
            json.dump(report, handle, ensure_ascii=False, indent=2)
            handle.write("\n")
    if args.markdown:
        text = markdown(report)
        if args.markdown == "-":
            print(text)
        else:
            with open(args.markdown, "a", encoding="utf-8") as handle:
                handle.write(text + "\n")
    return 0


SAMPLE = """
\x1b[0;36m═══ Gate 1: Build ═══\x1b[0m
[OK]    fine: 0 errors
\x1b[0;32m[OK]\x1b[0m    GATE: Build - PASSED (61.2s)
\x1b[0;36m═══ Gate 29: Performance Budget ═══\x1b[0m
[INFO]  g37 性能证据缺失，转人工复核
\x1b[0;33m[WARN]\x1b[0m  GATE: Sanitizer - WARNING (3.0s)
\x1b[0;31m[ERR]\x1b[0m   GATE: FanOut - FAILED (0.4s)
# note: input drift retry, attempts=2
\x1b[0;32m[OK]\x1b[0m    GATE: FanOut - PASSED (0.5s)
  Passed:   2
  Failed:   0
  Warnings: 1
  Skipped:  0
"""


def selftest():
    """五向自证：ANSI 剥离、同名门取末轮、判红优先排序、声明计数、理由不串门。"""
    def fail(msg):
        print("gate-report 自检 FAIL：{0}".format(msg), file=sys.stderr)
        return 1

    gates, counts, strict = parse(SAMPLE)
    if strict:
        return fail("非严格模式被误判为严格")
    by_name = {gate["name"]: gate for gate in gates}
    if by_name["FanOut"]["status"] != "passed":
        return fail("漂移复跑后未取末轮结论")
    if by_name["FanOut"]["attempts"] != 2:
        return fail("未记下同名门的出现次数")
    if by_name["Sanitizer"]["status"] != "warning":
        return fail("警告未识别")
    if order(gates)[0]["name"] != "Sanitizer":
        return fail("警告未排在通过之前")
    if counts != {"passed": 2, "failed": 0, "warnings": 1, "skipped": 0}:
        return fail("汇总计数解析错：{0}".format(counts))
    # 理由行：结论前的输出随门归档，且不跨门继承（Build 的 fine 行不得
    # 出现在警告上，也说明 verdict 处缓冲已清空）。
    if by_name["Sanitizer"]["evidence"] != ["[INFO]  g37 性能证据缺失，转人工复核"]:
        return fail("警告的理由行未归档：{0}".format(
            by_name["Sanitizer"]["evidence"]))
    if by_name["Build"]["evidence"] != ["[OK]    fine: 0 errors"]:
        return fail("通过门的理由行串门：{0}".format(by_name["Build"]["evidence"]))
    if by_name["FanOut"]["evidence"] != ["# note: input drift retry, attempts=2"]:
        return fail("复跑后未换成末轮的理由行")

    with tempfile.TemporaryDirectory(prefix="gate-report-") as tmp:
        log = tmp + "/gate.log"
        out = tmp + "/report.json"
        md = tmp + "/summary.md"
        with open(log, "w", encoding="utf-8") as handle:
            handle.write(SAMPLE)
        code = run(argparse.Namespace(log=log, json=out, markdown=md,
                                      annotate=False))
        if code != 0:
            return fail("正常日志解析返回 {0}".format(code))
        with open(out, encoding="utf-8") as handle:
            report = json.load(handle)
        if report["counts"] != {"passed": 2, "warning": 1, "failed": 0}:
            return fail("JSON 计数错：{0}".format(report["counts"]))
        if report["gates"][0]["name"] != "Sanitizer":
            return fail("JSON 未按判红优先排序")
        with open(md, encoding="utf-8") as handle:
            summary = handle.read()
        if "未达成的门及成因" not in summary or "g37 性能证据缺失" not in summary:
            return fail("markdown 未把成因单列")
        quiet = contextlib.redirect_stderr(io.StringIO())
        with quiet:
            code = run(argparse.Namespace(log=tmp + "/absent.log", json=None,
                                          markdown=None, annotate=False))
        if code != 2:
            return fail("日志缺失未返回 2")
    print("gate-report 自检通过：5 类解析口径 + 缺失日志退出码")
    return 0


def main(argv):
    parser = argparse.ArgumentParser(add_help=True)
    parser.add_argument("--log")
    parser.add_argument("--json")
    parser.add_argument("--markdown")
    parser.add_argument("--annotate", action="store_true")
    parser.add_argument("--selftest", action="store_true")
    args = parser.parse_args(argv)
    if args.selftest:
        return selftest()
    if not args.log:
        parser.error("需要 --log（或用 --selftest 自证）")
    return run(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
