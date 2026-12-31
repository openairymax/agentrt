#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2025-2026 SPHARX Ltd.
# SPDX-License-Identifier: AGPL-3.0-or-later OR Apache-2.0
"""生成 SPDX 2.3 JSON SBOM：覆盖已跟踪源码文件与子模块 pin。"""

import argparse
import datetime
import hashlib
import json
import pathlib
import subprocess


def git(root, *args):
    return subprocess.check_output(
        ["git", "-C", str(root), *args], text=True).strip()


def file_entry(root, rel, idx):
    digest = hashlib.sha256((root / rel).read_bytes()).hexdigest()
    return {
        "SPDXID": f"SPDXRef-File-{idx}",
        "fileName": rel,
        "checksums": [{"algorithm": "SHA256", "checksumValue": digest}],
        "licenseConcluded": "NOASSERTION",
        "copyrightText": "NOASSERTION",
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--version", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--repo", default=".")
    args = parser.parse_args()

    root = pathlib.Path(args.repo).resolve()
    version = args.version.lstrip("v")
    head = git(root, "rev-parse", "HEAD")
    stamp = git(root, "show", "-s", "--format=%cI", "HEAD")
    created = datetime.datetime.fromisoformat(stamp).astimezone(
        datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    packages = [{
        "SPDXID": "SPDXRef-Package-AgentRT",
        "name": "AirymaxRT",
        "versionInfo": version,
        "downloadLocation": "NOASSERTION",
        "filesAnalyzed": True,
        "licenseConcluded": "NOASSERTION",
        "licenseDeclared": "AGPL-3.0-or-later OR Apache-2.0",
        "copyrightText": "Copyright 2025-2026 SPHARX Ltd.",
    }]
    relationships = []
    files = []
    idx = 0
    for rel in git(root, "ls-files").splitlines():
        if not rel or not (root / rel).is_file():
            continue
        idx += 1
        entry = file_entry(root, rel, idx)
        files.append(entry)
        relationships.append({
            "spdxElementId": "SPDXRef-Package-AgentRT",
            "relationshipType": "CONTAINS",
            "relatedSpdxElement": entry["SPDXID"],
        })

    sub_idx = 0
    for line in git(root, "ls-tree", "HEAD").splitlines():
        meta, path = line.split("\t", 1)
        parts = meta.split()
        if len(parts) == 3 and parts[0] == "160000" and parts[1] == "commit":
            sub_idx += 1
            pkg_id = f"SPDXRef-Submodule-{sub_idx}"
            packages.append({
                "SPDXID": pkg_id,
                "name": path,
                "versionInfo": parts[2],
                "downloadLocation": "NOASSERTION",
                "filesAnalyzed": False,
                "licenseConcluded": "NOASSERTION",
                "licenseDeclared": "NOASSERTION",
                "copyrightText": "NOASSERTION",
                "externalRefs": [{
                    "referenceCategory": "PACKAGE-MANAGER",
                    "referenceType": "purl",
                    "referenceLocator": f"pkg:github/openairymax/{path}@{parts[2]}",
                }],
            })
            relationships.append({
                "spdxElementId": "SPDXRef-Package-AgentRT",
                "relationshipType": "CONTAINS",
                "relatedSpdxElement": pkg_id,
            })

    doc = {
        "SPDXID": "SPDXRef-DOCUMENT",
        "spdxVersion": "SPDX-2.3",
        "creationInfo": {
            "created": created,
            "creators": ["Tool: airymaxrt-sbom"],
            "licenseListVersion": "3.25",
        },
        "name": f"AirymaxRT-{version}",
        "dataLicense": "CC0-1.0",
        "documentNamespace":
            f"https://airymax.org/spdx/agentrt-{version}-{head[:12]}",
        "packages": packages,
        "files": files,
        "relationships": relationships,
    }
    out = pathlib.Path(args.out)
    out.write_text(json.dumps(doc, indent=1, ensure_ascii=False) + "\n",
                   encoding="utf-8")
    print(f"SBOM written: {out} ({len(files)} files, {sub_idx} submodules)")


if __name__ == "__main__":
    main()
