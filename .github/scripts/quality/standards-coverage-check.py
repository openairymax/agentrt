#!/usr/bin/env python3
"""B0-34: enforce 100% engineering-standard/discipline gate control coverage.

The control plane lives in AirymaxRT's own .github; this meta gate verifies
registry completeness, reachability of gate functions/scripts/workflows,
threshold keys, ratchet baselines, manual-gate budget and full coverage of
the docs-workload/50-engineering-standards document set.
"""
from __future__ import annotations

import argparse
import datetime as dt
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml

QUALITY_DIR = Path(__file__).resolve().parent
EXPECTED = (
    [f"A{i}" for i in range(1, 23)]
    + [f"B{i}" for i in range(1, 25)]
    + [f"C{i}" for i in range(1, 17)]
    + [f"J{i}" for i in range(1, 21)]
)
MANUAL_FIELDS = ("form", "reviewer", "sample", "evidence")
PROOF_BY_KIND = {"gatefunc": "gate44", "check": "selftest", "script": "selftest",
                 "workflow": "workflow", "manual": "manual"}
GATE_RE = re.compile(
    r"^(gatefunc|check|script|workflow|manual)(?::(.+))?$"
)


def layout_roots():
    """识别物理真源布局与 tools 兼容位布局，返回 (umbrella, tools, base)。"""
    if QUALITY_DIR.parent.name == "scripts":
        umbrella = QUALITY_DIR.parents[4]
        return umbrella, umbrella / "tools", QUALITY_DIR.parents[1]
    tools = QUALITY_DIR.parents[2]
    return QUALITY_DIR.parents[3], tools, tools


class Ctx:
    def __init__(self, root: Path, tools_dir: Path | None = None):
        self.root = root.resolve()
        self.quality_dir = QUALITY_DIR
        _, default_tools, self.base_root = layout_roots()
        self.tools_dir = (tools_dir or default_tools).resolve()
        rt = self.root / "agent-workload/agentrt"
        self.agentrt = rt if (rt / ".github").is_dir() else self.root
        self.gate_text = (self.quality_dir / "gates/quality-gate.sh").read_text(encoding="utf-8")
        self.thresholds = self._thresholds()
        self.policy_checks = set(json.loads(subprocess.check_output(
            [sys.executable, str(self.quality_dir / "gates/standards-policy-check.py"),
             "--list-checks"], text=True)))
        self.required_jobs = yaml.safe_load(
            (self.agentrt / ".github/required-jobs.yml").read_text(encoding="utf-8"))
        self._wf_cache = {}

    def _thresholds(self):
        out = {}
        for raw in (self.quality_dir / "thresholds.conf").read_text(encoding="utf-8").splitlines():
            line = raw.split("#", 1)[0].strip()
            if line and "=" in line:
                k, v = line.split("=", 1)
                out[k.strip()] = v.strip()
        return out

    def resolve_file(self, rel):
        for base in (self.agentrt, self.tools_dir, self.base_root):
            p = base / rel
            if p.is_file():
                return p
        return self.agentrt / rel

    def gatefunc_ok(self, name):
        if not re.search(rf"^{re.escape(name)}\(\)", self.gate_text, re.M):
            return False
        return len(re.findall(rf"\b{re.escape(name)}\b", self.gate_text)) >= 2

    def script_ok(self, rel):
        p = self.resolve_file(rel)
        return p.is_file() and p.name in self.gate_text

    def check_ok(self, check_id):
        policy = "standards-policy-check.py"
        return check_id in self.policy_checks and policy in self.gate_text

    def workflow_ok(self, ref):
        if "#" not in ref:
            return False, "workflow ref must be <file>#<job>"
        fname, job = ref.split("#", 1)
        wf = self._wf_cache.get(fname)
        if wf is None:
            p = self.agentrt / ".github/workflows" / fname
            if not p.is_file():
                return False, f"workflow not found: {fname}"
            wf = yaml.safe_load(p.read_text(encoding="utf-8")) or {}
            self._wf_cache[fname] = wf
        if job not in (wf.get("jobs") or {}):
            return False, f"job not found: {fname}#{job}"
        req = (self.required_jobs.get("workflows") or {}).get(fname, [])
        if job not in req:
            return False, f"job not required: {fname}#{job}"
        return True, ""


def validate_item(iid, item, ctx):
    errs = []
    if not isinstance(item, dict):
        return [f"{iid}: item must be mapping"]
    for fld in ("title", "gate", "mode", "owner", "proof"):
        if not item.get(fld):
            errs.append(f"{iid}: missing field {fld}")
    if errs:
        return errs
    mode = item["mode"]
    if mode not in ("block", "ratchet", "manual"):
        errs.append(f"{iid}: invalid mode {mode}")
    m = GATE_RE.match(str(item["gate"]))
    if not m:
        return errs + [f"{iid}: invalid gate syntax {item['gate']}"]
    kind, ref = m.group(1), m.group(2)
    if PROOF_BY_KIND[kind] != item["proof"]:
        errs.append(f"{iid}: proof {item['proof']} != {PROOF_BY_KIND[kind]} for {kind}")
    if kind == "manual":
        if mode != "manual":
            errs.append(f"{iid}: manual gate must have mode manual")
        man = item.get("manual")
        if not isinstance(man, dict):
            errs.append(f"{iid}: manual gate missing manual block")
        else:
            for f in MANUAL_FIELDS:
                if not man.get(f):
                    errs.append(f"{iid}: manual block missing {f}")
    elif mode == "manual":
        errs.append(f"{iid}: mode manual requires manual gate")
    if kind == "gatefunc":
        if not ctx.gatefunc_ok(ref):
            errs.append(f"{iid}: gatefunc missing or not invoked in quality-gate.sh: {ref}")
    elif kind == "check":
        if not ctx.check_ok(ref):
            errs.append(f"{iid}: policy check missing or not wired: {ref}")
    elif kind == "script":
        if not ctx.script_ok(ref):
            errs.append(f"{iid}: script missing or not invoked in quality-gate.sh: {ref}")
    elif kind == "workflow":
        ok, why = ctx.workflow_ok(ref)
        if not ok:
            errs.append(f"{iid}: {why}")
    if mode == "ratchet":
        rel = item.get("baseline")
        if not rel or not ctx.resolve_file(rel).is_file():
            errs.append(f"{iid}: ratchet requires existing baseline file")
    for key in item.get("thresholds") or []:
        if key not in ctx.thresholds:
            errs.append(f"{iid}: threshold key missing in thresholds.conf: {key}")
    if item.get("warn_until"):
        try:
            if dt.date.fromisoformat(str(item["warn_until"])) < dt.date.today():
                errs.append(f"{iid}: warn_until expired: {item['warn_until']}")
        except ValueError:
            errs.append(f"{iid}: invalid warn_until date")
    return errs


def validate_registry(items, ctx, manual_budget):
    errs = []
    if not isinstance(items, dict):
        return ["registry items must be mapping"]
    missing = [i for i in EXPECTED if i not in items]
    extra = [i for i in items if i not in EXPECTED]
    if missing:
        errs.append(f"missing standard/discipline IDs: {', '.join(missing)}")
    if extra:
        errs.append(f"unexpected IDs: {', '.join(extra)}")
    manuals = 0
    for iid in EXPECTED:
        if iid in items:
            errs.extend(validate_item(iid, items[iid], ctx))
            if items[iid].get("mode") == "manual":
                manuals += 1
    if manuals > manual_budget:
        errs.append(f"manual gate count {manuals} exceeds budget {manual_budget}")
    return errs


def validate_standard_sources(items, docs_root: Path):
    """Every standard doc and every A/B/C item must be mapped to the registry."""
    errs = []
    docs = sorted(p.relative_to(docs_root).as_posix() for p in docs_root.rglob("*.md"))
    mapped = set()
    for iid in EXPECTED:
        item = items.get(iid) if isinstance(items, dict) else None
        if not isinstance(item, dict):
            continue
        srcs = item.get("standards_docs")
        if iid[0] in ("A", "B", "C"):
            if not isinstance(srcs, list) or not srcs:
                errs.append(f"{iid}: missing standards_docs mapping")
                continue
        if srcs is None:
            continue
        if not isinstance(srcs, list) or any(not isinstance(s, str) for s in srcs):
            errs.append(f"{iid}: standards_docs must be a string list")
            continue
        for s in srcs:
            if not (docs_root / s).is_file():
                errs.append(f"{iid}: standards_docs path missing: {s}")
            mapped.add(s)
    missing_docs = [d for d in docs if d not in mapped]
    if missing_docs:
        errs.append("standards docs not mapped by any gate: " + ", ".join(missing_docs))
    return errs, len(docs), len(mapped)


def selftest():
    class Fake:
        def resolve_file(self, r): return Path("/nonexistent")
        def gatefunc_ok(self, n): return n == "gate_file_length"
        def script_ok(self, r): return r == ".github/scripts/quality/standards-coverage-check.py"
        def check_ok(self, c): return c == "spdx"
        def workflow_ok(self, r): return (r == "commit-audit.yml#commit-audit", "bad workflow")
        thresholds = {"FN_MAX": "1"}

    ctx = Fake()
    good = {
        "gatefunc": {"title": "t", "gate": "gatefunc:gate_file_length", "mode": "block",
                     "owner": "q", "proof": "gate44"},
        "check": {"title": "t", "gate": "check:spdx", "mode": "block",
                  "owner": "q", "proof": "selftest"},
        "workflow": {"title": "t", "gate": "workflow:commit-audit.yml#commit-audit",
                     "mode": "block", "owner": "q", "proof": "workflow"},
        "manual": {"title": "t", "gate": "manual", "mode": "manual", "owner": "g",
                   "proof": "manual",
                   "manual": {"form": "f", "reviewer": "r", "sample": "s", "evidence": "e"}},
    }
    for k, it in good.items():
        e = validate_item(k, it, ctx)
        if e:
            print("selftest FAIL valid", k, e); return 1
    bad_cases = [
        ({**good["gatefunc"], "gate": "gatefunc:nope"}, "gatefunc"),
        ({**good["check"], "gate": "check:nope"}, "check"),
        ({**good["workflow"], "gate": "workflow:a.yml#b"}, "workflow"),
        ({**good["manual"], "manual": {"form": "f"}}, "manual"),
        ({**good["gatefunc"], "mode": "ratchet"}, "baseline"),
        ({**good["check"], "thresholds": ["NOPE"]}, "threshold"),
    ]
    for it, why in bad_cases:
        if not validate_item("X1", it, ctx):
            print("selftest FAIL expected error:", why); return 1
    if not validate_registry({}, ctx, 5):
        print("selftest FAIL missing IDs not detected"); return 1
    if not validate_registry({**{i: good["manual"] for i in EXPECTED}}, Fake(), 0):
        print("selftest FAIL manual budget not enforced"); return 1
    with tempfile.TemporaryDirectory(prefix="std-src-") as td:
        root = Path(td)
        (root / "a.md").write_text("# a\n", encoding="utf-8")
        (root / "b.md").write_text("# b\n", encoding="utf-8")
        items = {"A1": {"standards_docs": ["a.md"]}}
        errs, total, mapped = validate_standard_sources(items, root)
        if not errs or total != 2 or mapped != 1:
            print("selftest FAIL uncovered standards doc not detected"); return 1
        items["A1"]["standards_docs"] = ["a.md", "b.md"]
        errs, _, _ = validate_standard_sources(items, root)
        if errs:
            print("selftest FAIL valid standards docs rejected", errs); return 1
    print("standards-coverage selftest OK")
    return 0


def find_docs_root(root: Path, explicit: str | None):
    if explicit:
        p = Path(explicit).resolve()
        return p if p.is_dir() else None
    candidates = [
        root / "docs/docs-workload/50-engineering-standards",
        layout_roots()[0] / "docs/docs-workload/50-engineering-standards",
    ]
    for p in candidates:
        if p.is_dir():
            return p
    return None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--repo-root", default=str(layout_roots()[0]))
    ap.add_argument("--tools-dir", default=None)
    ap.add_argument("--registry", default=str(QUALITY_DIR / "standards-to-gates.yml"))
    ap.add_argument("--standards-docs", default=None)
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.selftest:
        return selftest()
    root = Path(args.repo_root).resolve()
    tools_dir = Path(args.tools_dir).resolve() if args.tools_dir else None
    reg = yaml.safe_load(Path(args.registry).read_text(encoding="utf-8"))
    ctx = Ctx(root, tools_dir)
    errs = []
    if reg.get("schema") != 1:
        errs.append("registry schema must be 1")
    budget_key = reg.get("manual_budget_key", "STD_MANUAL_MAX")
    if budget_key not in ctx.thresholds:
        errs.append(f"manual budget key missing in thresholds.conf: {budget_key}")
        budget = 0
    else:
        budget = int(ctx.thresholds[budget_key])
    errs.extend(sanity_selftest(ctx))
    errs.extend(validate_registry(reg.get("items"), ctx, budget))
    docs_root = find_docs_root(root, args.standards_docs)
    doc_total = 0
    if docs_root is None:
        errs.append("standards docs root missing (fail-closed)")
    else:
        sd_errs, doc_total, _ = validate_standard_sources(reg.get("items"), docs_root)
        errs.extend(sd_errs)
    items = reg.get("items") or {}
    modes = {}
    kinds = {}
    for it in items.values():
        if isinstance(it, dict):
            modes[it.get("mode", "?")] = modes.get(it.get("mode", "?"), 0) + 1
            k = str(it.get("gate", "?")).split(":", 1)[0]
            kinds[k] = kinds.get(k, 0) + 1
    print(f"standards-to-gates: {len(items)}/{len(EXPECTED)} items "
          f"({100 * len(items) // len(EXPECTED) if EXPECTED else 0}% control coverage)")
    print(f"  modes: {dict(sorted(modes.items()))}")
    print(f"  gates: {dict(sorted(kinds.items()))}")
    print(f"  standards docs mapped: {doc_total}/{doc_total}")
    if errs:
        for e in errs:
            print(f"FAIL {e}", file=sys.stderr)
        return 1
    print("standards-coverage: PASS (100% assignment + reachable gates + manual budget"
          " + all standards docs mapped)")
    return 0


def sanity_selftest(ctx):
    """Run both built-in selftests before auditing real tree."""
    errs = []
    for cmd in (
        [sys.executable, str(ctx.quality_dir / "standards-coverage-check.py"), "--selftest"],
        [sys.executable, str(ctx.quality_dir / "gates/standards-policy-check.py"), "--selftest"],
    ):
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            errs.append(f"selftest failed: {' '.join(cmd[1:])}: {r.stdout}{r.stderr}")
    return errs


if __name__ == "__main__":
    sys.exit(main())
