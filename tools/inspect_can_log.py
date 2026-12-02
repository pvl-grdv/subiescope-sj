#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Inventory classic candump logs offline; never open a CAN device."""
import argparse
import collections
import json
import re
from pathlib import Path

LINE = re.compile(r"^\((\d+\.\d+)\)\s+(\S+)\s+([0-9A-Fa-f]{3,8})#([0-9A-Fa-f]*)$")

def inspect(path):
    counts = collections.Counter()
    dlcs = collections.Counter()
    interfaces = collections.Counter()
    valid = invalid = 0
    first = last = previous = None
    backwards = 0
    with path.open(encoding="utf-8") as f:
        for raw in f:
            line = raw.strip()
            if not line:
                continue
            m = LINE.fullmatch(line)
            if not m or len(m[4]) % 2 or len(m[4]) > 16 or int(m[3], 16) > 0x1FFFFFFF:
                invalid += 1
                continue
            t = float(m[1])
            if first is None:
                first = t
            if previous is not None and t < previous:
                backwards += 1
            previous = last = t
            address = m[3].upper()
            counts[address] += 1
            dlcs[f"{address}/{len(m[4]) // 2}"] += 1
            interfaces[m[2]] += 1
            valid += 1
    return {"frames": valid, "invalid_lines": invalid, "timestamp_reversals": backwards,
            "first_timestamp": first, "last_timestamp": last,
            "elapsed_seconds": None if first is None else last - first,
            "unique_ids": len(counts), "ids": sorted(counts.items()),
            "dlc_counts": sorted(dlcs.items()), "interfaces": dict(interfaces)}

def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("log", type=Path)
    args = ap.parse_args()
    print(json.dumps(inspect(args.log), indent=2))

if __name__ == "__main__":
    main()
