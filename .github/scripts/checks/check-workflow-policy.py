#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""工作流策略闸门（跨文件不变量）。

`actionlint` 只判单文件语法与表达式；「每个作业都有超时」「引用不落在
浮动分支」「凭据不整包继承」这类跨文件纪律没有任何判据承担，靠人工在
评审时记住，于是 release.yml 的三个复用作业长期没有 timeout，默认 6
小时挂死也没有红因。本闸门把这些纪律变成每次推送都跑的静态事实：
  1. 顶层 permissions 必须是映射（显式最小权限，不吃仓库默认令牌）；
  2. 普通作业必须声明正整数 timeout-minutes（默认 360min 过长，
     挂死的作业会占满 runner 且不产生任何红因）；复用工作流调用作业
     （带 uses:）反过来必须**不含** timeout-minutes——GitHub 的可复用
     作业键白名单里没有它，写了整份文件在推送期即 parse 失败，且这类
     失败只以「无作业的红色 run」出现，红因不进任何 step 日志；
  3. 顶层 concurrency 必填；唯一触发面是 workflow_call 的阶段文件
     豁免——并发单飞由调用方编排器（release.yml）表达；
  4. 外部 uses: 必须带 @ 且不得指向浮动分支（main/master/latest/HEAD），
     否则上游一改动就在无评审的情况下进入发行物；
  5. 禁止 secrets: inherit（段间按需显式传递，继承等于把写权扩散到
     每一段）；
  6. 带检查语义的作业不得用 if 按 event_name 排除 pull_request（否则
     检查空转，PR 绕过门禁）；
  7. 编排校验不得用 test -f / [ -f ] 存在性弱检查冒充（须走解析校验）。

用法: check-workflow-policy.py [workflows-dir]
      check-workflow-policy.py --selftest
退出: 0 通过 / 1 违例 / 2 读取或解析错误
"""

import contextlib
import io
import pathlib
import re
import sys
import tempfile

import yaml

FLOATING = {"main", "master", "latest", "head"}
CHECK_TOKENS = ("check", "validate", "verify", "lint", "audit", "scan", "gate", "policy")
STAGE_ONLY = {"workflow_call"}
# GitHub 对「调用可复用工作流」的作业只解析这几个键；任何多余键都会让
# 整份文件在推送期 parse 失败。actionlint 的 syntax-check 判同一条，两处
# 都保留：门禁在 actionlint 缺席时仍能独立给出红因。
CALL_KEYS = {"name", "uses", "with", "secrets", "needs", "if", "permissions"}
WEAK_COMPOSE = re.compile(r"(?:test\s+-f|\[\s+-f)\s+\S*compose\S*\.ya?ml")


def fail(msg):
    print(f"::error::{msg}", file=sys.stderr)


def load(path):
    try:
        with open(path, encoding="utf-8") as fh:
            doc = yaml.safe_load(fh)
    except (OSError, yaml.YAMLError) as exc:
        fail(f"无法解析 {path}: {exc}")
        sys.exit(2)
    if not isinstance(doc, dict) or not isinstance(doc.get("jobs"), dict):
        fail(f"{path} 缺少 jobs")
        sys.exit(2)
    return doc


def triggers(doc):
    """归一化 on: 触发面（字符串 / 列表 / 映射三种写法）。"""
    raw = doc.get("on", doc.get(True))
    if isinstance(raw, str):
        return {raw}
    if isinstance(raw, list):
        return {str(item) for item in raw}
    if isinstance(raw, dict):
        return {str(item) for item in raw}
    return set()


def uses_refs(node, out):
    """递归收集所有 uses: 值（作业级复用与步骤级动作都算）。"""
    if isinstance(node, dict):
        for key, val in node.items():
            if key == "uses" and isinstance(val, str):
                out.append(val)
            else:
                uses_refs(val, out)
    elif isinstance(node, list):
        for item in node:
            uses_refs(item, out)


def bad_ref(value):
    """浮动分支或缺失版本的外部引用返回 True；本地/容器引用不判。"""
    if value.startswith("./") or value.startswith("docker://"):
        return False
    if "@" not in value:
        return True
    ref = value.rsplit("@", 1)[1].strip().lower()
    return ref in FLOATING or not ref


def inherits_secrets(node):
    """结构判定 secrets: inherit（不扫文本，注释里的同名串不算违例）。"""
    if isinstance(node, dict):
        for key, val in node.items():
            if key == "secrets" and isinstance(val, str) and val.strip() == "inherit":
                return True
            if inherits_secrets(val):
                return True
    elif isinstance(node, list):
        return any(inherits_secrets(item) for item in node)
    return False


def run_scripts(node, out):
    """递归收集所有 run: 脚本正文，用于判 workflow 是否存在弱检查。"""
    if isinstance(node, dict):
        for key, val in node.items():
            if key == "run" and isinstance(val, str):
                out.append(val)
            else:
                run_scripts(val, out)
    elif isinstance(node, list):
        for item in node:
            run_scripts(item, out)


def check_file(path, problems):
    doc = load(path)
    name = path.name
    if not isinstance(doc.get("permissions"), dict):
        problems.append(f"{name}: 顶层 permissions 必须是映射（显式最小权限）")
    if "concurrency" not in doc and triggers(doc) != STAGE_ONLY:
        problems.append(f"{name}: 缺少顶层 concurrency（同一 ref 的重复运行需单飞）")
    for job_id, job in doc["jobs"].items():
        if not isinstance(job, dict):
            problems.append(f"{name}: 作业 {job_id} 不是映射")
            continue
        if "uses" in job:
            extra = sorted(set(job) - CALL_KEYS)
            if extra:
                problems.append(
                    f"{name}: 复用作业 {job_id} 含不允许的键 {'/'.join(extra)}"
                    "（可复用工作流调用只接受 "
                    "name/uses/with/secrets/needs/if/permissions）")
            continue
        timeout = job.get("timeout-minutes")
        if not isinstance(timeout, int) or timeout <= 0:
            problems.append(f"{name}: 作业 {job_id} 缺少正整数 timeout-minutes")
        cond = job.get("if")
        if isinstance(cond, str) and "github.event_name" in cond:
            ident = f"{job_id} {job.get('name', '')}".lower()
            if any(tok in ident for tok in CHECK_TOKENS) and "pull_request" not in cond:
                problems.append(
                    f"{name}: 检查作业 {job_id} 不得用 if 按 event_name 排除 pull_request")
    refs = []
    uses_refs(doc.get("jobs"), refs)
    for value in refs:
        if bad_ref(value):
            problems.append(f"{name}: uses 引用未固定版本（{value}）")
    if inherits_secrets(doc.get("jobs")):
        problems.append(f"{name}: 禁止 secrets: inherit（段间按需显式传递）")
    scripts = []
    run_scripts(doc.get("jobs"), scripts)
    for body in scripts:
        if WEAK_COMPOSE.search(body):
            problems.append(
                f"{name}: 编排弱检查 test -f compose 不得存在，须调用解析校验")
            break
    return len(doc["jobs"])


def main(argv):
    root = pathlib.Path(argv[1] if len(argv) > 1 else ".github/workflows")
    if not root.is_dir():
        fail(f"目录不存在: {root}")
        return 2
    files = sorted(root.glob("*.yml")) + sorted(root.glob("*.yaml"))
    if not files:
        fail(f"{root} 下没有工作流文件")
        return 2
    problems, jobs = [], 0
    for path in files:
        jobs += check_file(path, problems)
    if problems:
        for item in problems:
            fail(item)
        print(f"工作流策略违例 {len(problems)} 处（{len(files)} 文件）", file=sys.stderr)
        return 1
    print(f"工作流策略通过：{len(files)} 文件 / {jobs} 作业")
    return 0


# 反例注入（selftest）：五条判据各自至少一个反例，缺一即自证失效。
# 每条反例只改动一处纪律，其余部分保持合规——这样判红只能由被测判据产生，
# 不会因为「文件本来就坏」而误判成判据有效。合规基线里额外放一份
# workflow_call 阶段文件，证明 concurrency 豁免不是把判据整个关掉。
BASE_JOB = """\
permissions:
  contents: read
concurrency:
  group: probe
jobs:
  build:
    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - run: "true"
"""

CASES = [
    # (文件名, 内容, 期望判红的关键片段)
    ("p1.yml", "concurrency:\n  group: probe\njobs:\n  build:\n"
               "    runs-on: ubuntu-latest\n    timeout-minutes: 10\n"
               "    steps:\n      - run: \"true\"\n", "顶层 permissions"),
    ("p2.yml", "permissions:\n  contents: read\nconcurrency:\n  group: probe\n"
               "jobs:\n  build:\n    runs-on: ubuntu-latest\n"
               "    steps:\n      - run: \"true\"\n", "timeout-minutes"),
    ("p2b.yml", "permissions:\n  contents: read\nconcurrency:\n  group: probe\n"
                "jobs:\n  call:\n    uses: ./.github/workflows/stage.yml\n"
                "    timeout-minutes: 10\n", "不允许的键"),
    ("p3.yml", "permissions:\n  contents: read\non: push\njobs:\n  build:\n"
               "    runs-on: ubuntu-latest\n    timeout-minutes: 10\n"
               "    steps:\n      - run: \"true\"\n", "concurrency"),
    ("p4.yml", BASE_JOB + "      - uses: actions/checkout@main\n", "未固定版本"),
    ("p5.yml", BASE_JOB + "      - run: \"true\"\n    secrets: inherit\n",
     "secrets: inherit"),
    ("p6.yml", "permissions:\n  contents: read\nconcurrency:\n  group: probe\n"
               "jobs:\n  validate:\n    if: github.event_name == 'schedule'\n"
               "    runs-on: ubuntu-latest\n    timeout-minutes: 10\n"
               "    steps:\n      - run: \"true\"\n", "不得用 if 按 event_name 排除 pull_request"),
    ("p7.yml", "permissions:\n  contents: read\nconcurrency:\n  group: probe\n"
               "jobs:\n  orchestrate:\n    runs-on: ubuntu-latest\n    timeout-minutes: 10\n"
               "    steps:\n      - run: test -f docker-compose.yml\n",
     "编排弱检查"),
]


def run_dir(root):
    """跑一次判据，返回 (退出码, stderr 文本)。

    load() 对解析失败直接 sys.exit(2)：自证里必须把它当成「返回 2」而不是
    让 SystemExit 掀掉自证进程——否则坏语法一例会把整条自证打成无结论。
    """
    err = io.StringIO()
    out = io.StringIO()
    try:
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(out):
            rc = main(["check-workflow-policy.py", str(root)])
    except SystemExit as exc:
        rc = exc.code if isinstance(exc.code, int) else 2
    return rc, err.getvalue()


def selftest():
    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        (root / "clean.yml").write_text(BASE_JOB, encoding="utf-8")
        (root / "stage.yml").write_text(
            "permissions:\n  contents: read\non: workflow_call\njobs:\n  run:\n"
            "    runs-on: ubuntu-latest\n    timeout-minutes: 10\n"
            "    steps:\n      - run: \"true\"\n",
            encoding="utf-8",
        )
        rc, err = run_dir(root)
        if rc != 0:
            print(f"FAIL workflow-policy selftest 合规基线被判红（rc={rc}）\n{err}", file=sys.stderr)
            return 1
        for name, body, token in CASES:
            (root / "clean.yml").unlink()
            (root / name).write_text(body, encoding="utf-8")
            rc, err = run_dir(root)
            if rc != 1 or token not in err:
                print(f"FAIL workflow-policy selftest {name} 未按「{token}」判红（rc={rc}）\n{err}",
                      file=sys.stderr)
                return 1
            (root / name).unlink()
            (root / "clean.yml").write_text(BASE_JOB, encoding="utf-8")
        (root / "brok.yml").write_text("jobs: [\n", encoding="utf-8")
        rc, _ = run_dir(root)
        if rc != 2:
            print(f"FAIL workflow-policy selftest 坏 YAML 未判 rc=2（rc={rc}）", file=sys.stderr)
            return 1
    print("PASS workflow-policy selftest 七判据逐条判红 / 合规与 workflow_call 放行 / 坏语法 rc=2")
    return 0


if __name__ == "__main__":
    sys.exit(selftest() if "--selftest" in sys.argv else main(sys.argv))
