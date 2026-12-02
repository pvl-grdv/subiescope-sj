#!/usr/bin/env python3
"""Verify original research artifacts against the manifest; no external dependencies."""
from pathlib import Path
import argparse
import csv
import hashlib
import sys


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from subarukit.archive import archive_root

def verify(root, manifest):
    failures = 0
    with manifest.open(encoding="utf-8", newline="") as f:
        for row in csv.DictReader(f, delimiter="\t"):
            p = root / row["path"]
            if not p.is_file():
                print(f"MISSING {row['path']}")
                failures += 1
                continue
            sha = hashlib.sha256()
            with p.open("rb") as source:
                for block in iter(lambda: source.read(1024 * 1024), b""):
                    sha.update(block)
            if p.stat().st_size != int(row["bytes"]) or sha.hexdigest() != row["sha256"]:
                print(f"MISMATCH {row['path']}")
                failures += 1
            else:
                print(f"OK {row['path']}")
    print(f"Failures: {failures}")
    return 1 if failures else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=archive_root(), help="Base directory for manifest entries")
    parser.add_argument("--manifest", type=Path, help="TSV with path, bytes and sha256 columns")
    args = parser.parse_args()
    manifest = args.manifest or args.root / "references" / "originals-manifest.tsv"
    return verify(args.root, manifest)


if __name__ == "__main__":
    sys.exit(main())
