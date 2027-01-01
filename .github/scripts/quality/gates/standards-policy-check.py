#!/usr/bin/env python3
"""Run engineering-standard policy rules with a monotonic ratchet baseline."""
from __future__ import annotations

import argparse
import json
import shutil
import sys
import tempfile
from pathlib import Path

QUALITY_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(QUALITY_DIR))
import standards_policy_rules as rules  # noqa: E402


def parse_thresholds(path: Path) -> dict:
    conf = {}
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.split("#", 1)[0].strip()
        if not line or "=" not in line:
            continue
        key, val = line.split("=", 1)
        conf[key.strip()] = val.strip()
    return conf


def load_baseline(path: Path) -> dict:
    if not path.is_file():
        raise SystemExit(f"standards-policy baseline missing (fail-closed): {path}")
    data = json.loads(path.read_text(encoding="utf-8"))
    if data.get("schema") != 1 or not isinstance(data.get("checks"), dict):
        raise SystemExit(f"standards-policy baseline invalid schema: {path}")
    return data["checks"]


def evaluate(results: dict, baseline: dict):
    failures = []
    for check, hits in results.items():
        allowed = baseline.get(check, {})
        for key, count in sorted(hits.items()):
            limit = int(allowed.get(key, 0))
            if count > limit:
                failures.append(f"{check}: {key} = {count} > baseline {limit}")
            elif count < limit:
                print(f"  [ratchet-reducible] {check}: {key} = {count} < {limit}")
    return failures


def selftest() -> int:
    base_files = {
        "agent-workload/agentrt/LICENSE": "AGPL-3.0-or-later OR Apache-2.0\n",
        "agent-workload/agentrt/LICENSES/MIT.txt": "MIT\n",
        "agent-workload/agentrt/README.md": "# x\n",
        "agent-workload/agentrt/README_zh.md": "# x\n",
        "agent-workload/agentrt/.clang-format": "SortIncludes: false\n",
    }
    cases = {
        "spdx": {"agent-workload/agentrt/daemons/demo/src/a.c": "int x;\n"},
        "todo-issue": {"agent-workload/agentrt/daemons/demo/src/a.c": "/* TODO fix */\n"},
        "if0": {"agent-workload/agentrt/daemons/demo/src/a.c": "#if 0\n#endif\n"},
        "fatal-assert": {"agent-workload/agentrt/daemons/demo/src/a.c": "BUG_ON(1);\n"},
        "terms": {"agent-workload/agentrt/daemons/demo/src/a.c": "/* master */\n"},
        "guard-format": {
            "agent-workload/agentrt/daemons/demo/src/a.h": "int x;\n",
            "agent-workload/agentrt/.clang-format": "SortIncludes: true\n",
        },
        "macro-dowhile": {
            "agent-workload/agentrt/daemons/demo/src/a.h": "#define M(x) { \\\n x; }\n"
        },
        "format-basic": {"agent-workload/agentrt/daemons/demo/src/a.c": "int x; \n"},
        "fn-size": {
            "agent-workload/agentrt/daemons/demo/src/a.c": (
                "int long_fn(void)\n{\n" + "    int a = 0;\n" * 85 + "    return 0;\n}\n"
            )
        },
        "naming": {
            "agent-workload/agentrt/daemons/demo/src/a.c": (
                "int foo_abcdefghijklmnopqr(void)\n{\n    return 0;\n}\n"
            )
        },
        "error-code": {"agent-workload/agentrt/daemons/demo/src/a.c": "AIRY_ERR_OLD\n"},
        "obfuscation": {
            "agent-workload/agentrt/daemons/demo/src/a.c": r'const char *s = "\u0041";' + "\n"
        },
        "include-hygiene": {
            "agent-workload/agentrt/daemons/demo/src/a.c": '#include "x.h"\n#include "x.h"\n'
        },
        "secrets": {
            "agent-workload/agentrt/daemons/demo/src/a.c": 'const char *k = "AKIAABCDEFGHIJKLMNOP";\n'  # gitleaks:allow
        },
        "doc-links": {"agent-workload/agentrt/README.md": "[x](missing.md)\n"},
        "orchestration": {
            "agent-workload/sdk/docker/compose.yml": (
                "services:\n  a:\n    build:\n      context: ./missing\n"
            )
        },
        "license-meta": {},
        "legacy-log": {
            "agent-workload/products/memoryrovol/src/a.c": 'LOG_ERROR("x");\n'
        },
    }
    th = {"STD_FN_MAX_LINES": "80", "STD_FN_MAX_LOCALS": "10",
          "STD_FN_NAME_MAX": "30", "STD_FN_ACTION_MAX": "15"}
    for check, files in cases.items():
        tmp = Path(tempfile.mkdtemp(prefix="std-policy-test-"))
        try:
            for rel, content in base_files.items():
                if check == "license-meta":
                    continue
                p = tmp / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(content, encoding="utf-8")
            for rel, content in files.items():
                p = tmp / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(content, encoding="utf-8")
            out = rules.RULES[check](tmp, th)
            if not out:
                print(f"selftest FAIL: rule {check} did not detect synthetic violation")
                return 1
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    if evaluate({"spdx": {"a": 1}}, {"spdx": {"a": 1}}):
        print("selftest FAIL: equal-to-baseline must pass")
        return 1
    if not evaluate({"spdx": {"a": 2}}, {"spdx": {"a": 1}}):
        print("selftest FAIL: baseline growth must fail")
        return 1
    print(f"standards-policy selftest OK ({len(cases)} rules)")
    return 0


def default_repo_root() -> Path:
    if QUALITY_DIR.parent.name == "scripts":
        return QUALITY_DIR.parents[4]
    return QUALITY_DIR.parents[3]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo-root", default=str(default_repo_root()))
    ap.add_argument("--baseline", default=str(QUALITY_DIR / "standards-policy-baseline.json"))
    ap.add_argument("--update-baseline", action="store_true")
    ap.add_argument("--list-checks", action="store_true")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.list_checks:
        print(json.dumps(sorted(rules.RULES), ensure_ascii=False))
        return 0
    if args.selftest:
        return selftest()

    root = Path(args.repo_root).resolve()
    thresholds = parse_thresholds(QUALITY_DIR / "thresholds.conf")
    results = {}
    for name, fn in sorted(rules.RULES.items()):
        hits = fn(root, thresholds)
        results[name] = hits
        print(f"  [policy] {name}: {'PASS' if not hits else str(len(hits)) + ' baseline-listed file(s)'}")
    if args.update_baseline:
        payload = {"schema": 1, "checks": results}
        Path(args.baseline).write_text(
            json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        print(f"baseline updated: {args.baseline}")
        return 0
    failures = evaluate(results, load_baseline(Path(args.baseline)))
    if failures:
        for f in failures:
            print(f"FAIL {f}", file=sys.stderr)
        print(f"standards-policy: {len(failures)} unbaselined violation(s)")
        return 1
    print(f"standards-policy: PASS ({len(rules.RULES)} rules)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
