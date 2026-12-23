#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""Remove corrupt lines from mem_d's line-delimited JSON store.

0.1.16 N-2：存量 mem.jsonl 中截断/非法 UTF-8 的行会被召回并触发上游 400。
本脚本逐行校验 UTF-8 与 JSON 对象合法性，默认先备份原文件（<file>.bak-<ts>），
再以原子替换写入只含合法行的文件。`--dry-run` 只报告问题行，不落盘。
"""

import argparse
import datetime
import json
import os
import sys
import tempfile


def default_path() -> str:
    home = os.environ.get("AIRY_HOME") or os.path.join(os.path.expanduser("~"), ".airymaxrt")
    data_dir = os.environ.get("AIRY_DATA_DIR") or os.path.join(home, "data")
    return os.path.join(data_dir, "agentrt", "memory", "mem.jsonl")


def validate_line(raw: bytes) -> bool:
    if not raw.strip():
        return False
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        return False
    try:
        obj = json.loads(text)
    except json.JSONDecodeError:
        return False
    return isinstance(obj, dict)


def scan(path: str):
    with open(path, "rb") as f:
        raw = f.read()
    keep = []
    bad = []
    total = 0
    for idx, line in enumerate(raw.splitlines(keepends=True), 1):
        total += 1
        if validate_line(line):
            keep.append(line if line.endswith(b"\n") else line + b"\n")
        else:
            bad.append(idx)
    return total, keep, bad


def backup_path(path: str) -> str:
    stamp = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
    candidate = f"{path}.bak-{stamp}"
    seq = 1
    while os.path.exists(candidate):
        candidate = f"{path}.bak-{stamp}-{seq}"
        seq += 1
    return candidate


def atomic_write(path: str, data: bytes) -> None:
    st = os.stat(path)
    fd, tmp = tempfile.mkstemp(prefix=".mem.jsonl.tmp.", dir=os.path.dirname(path) or ".")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, st.st_mode & 0o777)
        with open(tmp, "rb") as f:
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except Exception:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def selftest() -> int:
    tmpdir = tempfile.mkdtemp(prefix="mem-jsonl-repair-st-")
    try:
        path = os.path.join(tmpdir, "mem.jsonl")
        good1 = b'{"record_id":"a","data":"ok","len":2}\n'
        bad_utf8 = b'{"record_id":"b","data":"\xff\xfe","len":1799}\n'
        bad_json = b'{"record_id":"c"\n'
        good2 = b'{"record_id":"d","data":"tail","len":4}'
        with open(path, "wb") as f:
            f.write(good1 + bad_utf8 + bad_json + good2)

        total, keep, bad = scan(path)
        assert total == 4 and bad == [2, 3] and len(keep) == 2, (total, bad, keep)

        # --dry-run 不修改文件、不产生备份
        before = open(path, "rb").read()
        total, keep, bad = scan(path)
        assert open(path, "rb").read() == before
        assert not [n for n in os.listdir(tmpdir) if ".bak-" in n]

        bak = backup_path(path)
        with open(bak, "wb") as f:
            f.write(before)
        atomic_write(path, b"".join(keep))
        after = open(path, "rb").read()
        assert after == good1 + good2 + b"\n", after
        assert os.path.exists(bak) and open(bak, "rb").read() == before
        print("PASS mem-jsonl-repair selftest")
        return 0
    finally:
        for name in os.listdir(tmpdir):
            try:
                os.unlink(os.path.join(tmpdir, name))
            except OSError:
                pass
        os.rmdir(tmpdir)


def main() -> int:
    ap = argparse.ArgumentParser(description="repair corrupt lines in mem.jsonl")
    ap.add_argument("path", nargs="?", default=None, help="mem.jsonl path (default: $AIRY_DATA_DIR/agentrt/memory/mem.jsonl)")
    ap.add_argument("--dry-run", action="store_true", help="report without writing or backup")
    ap.add_argument("--selftest", action="store_true", help="run built-in fixture test")
    args = ap.parse_args()

    if args.selftest:
        return selftest()

    path = args.path or default_path()
    if not os.path.isfile(path):
        print(f"mem-jsonl-repair: file not found: {path}", file=sys.stderr)
        return 2

    total, keep, bad = scan(path)
    print(f"total={total} valid={len(keep)} bad={len(bad)}" + (f" bad_lines={bad}" if bad else ""))

    if args.dry_run:
        print("dry-run: no file modified")
        return 0
    if not bad:
        print("clean: no backup written")
        return 0

    bak = backup_path(path)
    with open(path, "rb") as src, open(bak, "wb") as dst:
        dst.write(src.read())
        dst.flush()
        os.fsync(dst.fileno())
    atomic_write(path, b"".join(keep))
    print(f"repaired: removed {len(bad)} bad line(s), backup={bak}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
