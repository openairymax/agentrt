#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""Assert every required job succeeded on a commit and record CI evidence."""

import argparse
import json
import os
import pathlib
import sys
import urllib.request


def required_jobs(path):
    jobs = []
    in_workflows = False
    for raw in pathlib.Path(path).read_text(encoding="utf-8").splitlines():
        if raw.startswith("workflows:"):
            in_workflows = True
            continue
        if not in_workflows or raw.lstrip().startswith("#") or not raw.strip():
            continue
        s = raw.strip()
        if s.startswith("- "):
            jobs.append(s[2:].strip())
        elif not raw.startswith(" "):
            break
    return jobs


def fetch_checks(repo, sha, token):
    checks = []
    page = 1
    while page <= 10:
        url = (f"https://api.github.com/repos/{repo}/commits/{sha}/check-runs"
               f"?per_page=100&page={page}")
        req = urllib.request.Request(url, headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "User-Agent": "agentrt-release-evidence",
        })
        with urllib.request.urlopen(req, timeout=30) as resp:
            data = json.load(resp)
        batch = data.get("check_runs", [])
        checks.extend(batch)
        if len(batch) < 100:
            break
        page += 1
    return checks


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sha", default="")
    ap.add_argument("--required", default=".github/required-jobs.yml")
    ap.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "openairymax/agentrt"))
    ap.add_argument("--out", default="")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()

    jobs = required_jobs(args.required)
    if args.selftest:
        assert "quality-gate" in jobs and "linux-build-test-coverage" in jobs
        print("release-evidence selftest PASS")
        return 0

    if not args.sha:
        print("::error::--sha is required unless --selftest is set", file=sys.stderr)
        return 2

    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN")
    if not token:
        print("::error::GH_TOKEN/GITHUB_TOKEN missing; cannot verify required jobs", file=sys.stderr)
        return 2
    checks = fetch_checks(args.repo, args.sha, token)
    by_name = {}
    for c in checks:
        by_name.setdefault(c.get("name", ""), []).append(c)

    failed, missing, evidence = [], [], []
    for job in jobs:
        runs = by_name.get(job, [])
        if not runs:
            missing.append(job)
            continue
        ok = [r for r in runs if r.get("conclusion") == "success"]
        if not ok:
            failed.append(job)
        for r in runs:
            evidence.append({
                "job": job,
                "id": r.get("id"),
                "status": r.get("status"),
                "conclusion": r.get("conclusion"),
                "url": r.get("html_url", ""),
            })

    record = {
        "sha": args.sha,
        "repo": args.repo,
        "required_total": len(jobs),
        "missing": missing,
        "failed": failed,
        "checks": evidence,
    }
    out = args.out or f"release-evidence-{args.sha[:12]}.json"
    pathlib.Path(out).write_text(json.dumps(record, indent=2, ensure_ascii=False) + "\n")
    if missing or failed:
        print(f"::error::CI evidence incomplete on {args.sha}: missing={missing} failed={failed}",
              file=sys.stderr)
        return 1
    print(f"CI evidence OK: {len(jobs)} required jobs passed on {args.sha}; written to {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
