#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""改动文件行覆盖报告。

用法：changed-file-coverage.py <coverage.xml> <file>...

从 gcovr 生成的 Cobertura XML 中提取指定源文件的行覆盖，逐文件打印；
不足 100% 以 GitHub warning annotation 标出，缺失数据的文件以 notice 标出。
本脚本只报告、不改变退出码之外的行为（调用方以 || true 包裹），供版本
回执引用实测值，不充当硬门禁——存量文件历史覆盖不均，硬门禁会误伤
非本轮改动。
"""

import sys
import xml.etree.ElementTree as ET


def main(argv):
    if len(argv) < 3:
        print("usage: changed-file-coverage.py <coverage.xml> <file>...", file=sys.stderr)
        return 2
    xml_path = argv[1]
    wanted = {p for p in argv[2:] if p}
    root = ET.parse(xml_path).getroot()

    rows = []
    for cls in root.iter("class"):
        name = cls.get("filename", "")
        if not any(name.endswith(w) for w in wanted):
            continue
        hits = [int(l.get("hits")) for l in cls.iter("line") if l.get("hits") is not None]
        if hits:
            rows.append((name, sum(1 for h in hits if h > 0), len(hits)))

    for name, cov, total in sorted(rows):
        pct = 100.0 * cov / total
        print("%6.1f%%  %d/%d  %s" % (pct, cov, total, name))
        if pct < 100.0:
            print("::warning::changed file below 100%% line coverage: %s (%d/%d)"
                  % (name, cov, total))

    covered = {name for name, _, _ in rows}
    for name in sorted(wanted - covered):
        print("::notice::no coverage data for changed file: %s" % name)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
