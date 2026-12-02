#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Verify and normalize the pinned OBDb snapshot without network or hardware."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from subarukit.catalog import CatalogError, DATA_DIR, load_catalog


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--year", type=int, default=2017, help="model year for source applicability labels")
    parser.add_argument("--data-dir", type=Path, default=DATA_DIR, help="local source snapshot and manifest")
    parser.add_argument("--output", type=Path, help="normalized JSON output (default: data-dir/forester-YEAR.catalog.json)")
    parser.add_argument("--check", action="store_true", help="verify source hashes and compare the existing normalized file")
    args = parser.parse_args(argv)
    output = args.output or args.data_dir / f"forester-{args.year}.catalog.json"
    try:
        catalog = load_catalog(year=args.year, data_dir=args.data_dir)
        protected = {(args.data_dir / "manifest.json").resolve()}
        protected.update((args.data_dir / entry["file"]).resolve() for entry in catalog.source["files"])
        if output.resolve() in protected:
            raise CatalogError("output would overwrite an original source or its manifest")
        serialized = json.dumps(catalog.to_dict(), ensure_ascii=False, indent=2, allow_nan=False) + "\n"
        if args.check:
            if output.read_text(encoding="utf-8") != serialized:
                raise CatalogError("normalized catalog differs from the checked source; regenerate it")
        else:
            output.parent.mkdir(parents=True, exist_ok=True)
            output.write_text(serialized, encoding="utf-8")
    except (CatalogError, OSError) as exc:
        print(f"Catalog error: {exc}", file=sys.stderr)
        return 1
    print(json.dumps({"checked" if args.check else "written": str(output), **catalog.summary()}, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
