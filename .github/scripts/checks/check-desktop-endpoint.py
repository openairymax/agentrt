#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""桌面端前后端端口同源门禁（B9-11）。

判据：
  1. `sdk/desktop/src/constants/endpoints.ts` 的默认端口与
     `src-tauri/src/backend_client.rs` 的 DEFAULT_GATEWAY_PORT 相等；
  2. `sdk/desktop` 源树不得残留 8080 默认端口（避免打包后断链）。

用法: check-desktop-endpoint.py <agent-workload-root>
      check-desktop-endpoint.py --selftest
退出: 0 通过 / 1 违例 / 2 环境错误
"""
import pathlib
import re
import sys
import tempfile

TS_PORT = re.compile(r"\|\|\s*(\d+)\s*;")
RS_PORT = re.compile(r"DEFAULT_GATEWAY_PORT\s*:\s*u16\s*=\s*(\d+)")
SKIP = {"node_modules", "target", "dist", ".git"}


def scan(root):
    ts = root / "sdk/desktop/src/constants/endpoints.ts"
    rs = root / "sdk/desktop/src-tauri/src/backend_client.rs"
    for path in (ts, rs):
        if not path.is_file():
            print(f"::error::缺少端口权威文件: {path}", file=sys.stderr)
            return 2, []
    m_ts = TS_PORT.search(ts.read_text(encoding="utf-8"))
    m_rs = RS_PORT.search(rs.read_text(encoding="utf-8"))
    if not m_ts or not m_rs:
        print("::error::无法从桌面端源码解析默认端口", file=sys.stderr)
        return 2, []
    problems = []
    if m_ts.group(1) != m_rs.group(1):
        problems.append(
            f"前后端端口不一致: endpoints.ts={m_ts.group(1)} "
            f"backend_client.rs={m_rs.group(1)}")
    for path in sorted((root / "sdk/desktop").rglob("*")):
        if any(part in SKIP for part in path.parts) or not path.is_file():
            continue
        if path.suffix not in {".ts", ".tsx", ".rs", ".json", ".yaml", ".yml"}:
            continue
        try:
            text = path.read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        for lineno, line in enumerate(text.splitlines(), 1):
            if re.search(r"\b8080\b", line):
                problems.append(
                    f"8080 残留: {path.relative_to(root)}:{lineno}")
    return (1 if problems else 0), problems


def main(argv):
    root = pathlib.Path(argv[1] if len(argv) > 1 else ".").resolve()
    rc, problems = scan(root)
    if rc == 2:
        return 2
    for item in problems:
        print(f"::error::{item}", file=sys.stderr)
    if rc == 1:
        return 1
    print("PASS desktop-endpoint: frontend=backend default port, no 8080 residue")
    return 0


def selftest():
    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        tsdir = root / "sdk/desktop/src/constants"
        rsdir = root / "sdk/desktop/src-tauri/src"
        tsdir.mkdir(parents=True)
        rsdir.mkdir(parents=True)
        ts = tsdir / "endpoints.ts"
        rs = rsdir / "backend_client.rs"
        ts.write_text("export const P = Number(x) || 2027;\n", encoding="utf-8")
        rs.write_text("const DEFAULT_GATEWAY_PORT: u16 = 2027;\n", encoding="utf-8")
        if main(["x", str(root)]) != 0:
            print("FAIL desktop-endpoint 合规基线被判红", file=sys.stderr)
            return 1
        ts.write_text("export const P = Number(x) || 8080;\n", encoding="utf-8")
        if main(["x", str(root)]) != 1:
            print("FAIL desktop-endpoint 8080 漂移未判红", file=sys.stderr)
            return 1
    print("PASS desktop-endpoint selftest")
    return 0


if __name__ == "__main__":
    sys.exit(selftest() if "--selftest" in sys.argv else main(sys.argv))
