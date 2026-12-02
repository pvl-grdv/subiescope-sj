"""Offline lookup and JSON export for the Forester SSM4 profile."""
# SPDX-License-Identifier: GPL-3.0-or-later
import json
import os
from pathlib import Path
from tempfile import NamedTemporaryFile

from .ssm4_profile import export_forester_profile


def add_arguments(parser):
    parser.add_argument("--db", type=Path, default=Path(os.environ.get("SUBIESCOPE_SSM4_DB") or "."),
                        help="Directory containing local decoded NA XML tables (default: SUBIESCOPE_SSM4_DB or the current directory)")
    parser.add_argument("--ecu", help="Show definitions for one ECU family, e.g. 12022")
    parser.add_argument("--search", help="Find a channel, PID, DTC, or English label")
    parser.add_argument("--details", action="store_true",
                        help="Include source attributes and value patterns for matching definitions")
    parser.add_argument("--export", type=Path, metavar="FILE",
                        help="Write the full profile to a new JSON file for local import")


def _export(profile, path):
    # Publish only after serialization has succeeded. An existing file is preserved.
    with NamedTemporaryFile(dir=path.parent, mode="w", encoding="utf-8", delete=False) as out:
        temp = Path(out.name)
        try:
            json.dump(profile, out, ensure_ascii=False, separators=(",", ":"))
            out.write("\n")
            out.flush()
            os.link(temp, path)
        finally:
            temp.unlink()


def run(args):
    if args.details and not (args.ecu or args.search):
        raise ValueError("--details requires --ecu or --search")
    if args.export and (args.ecu or args.search):
        raise ValueError("--export writes the full profile; use --ecu or --search for terminal lookup")
    profile = export_forester_profile(args.db)
    ecus = profile["ecus"]
    if args.export:
        _export(profile, args.export)
        print(f"Exported {len(ecus)} ECU variants to {args.export}")
        return 0
    if args.ecu:
        ecus = [ecu for ecu in ecus if ecu["id"] == args.ecu]
        if not ecus:
            raise ValueError(f"No ECU family {args.ecu} in {profile['profile']}")
    if not (args.search or args.ecu):
        print("Family\tSystem\tDTM rows\tDTC rows")
        for ecu in ecus:
            print(ecu["id"], ecu["system"], len(ecu["dtm"]), len(ecu["dtc"]), sep="\t")
        return 0
    query = (args.search or "").casefold().strip()
    if query.startswith("0x"):
        query = query[2:]
    print("Family\tSystem\tTable\tChannel\tPID or DTC\tLabel\tUnit")
    matches = 0
    for ecu in ecus:
        for table in ("dtm", "dtc"):
            for row in ecu[table]:
                fields = [row.get("channel_id", ""), row.get("pid") or row.get("code", ""),
                          row["label"], row.get("unit", "")]
                if query and not any(query in value.casefold() for value in fields):
                    continue
                print(ecu["id"], ecu["system"], table.upper(), *fields, sep="\t")
                if args.details:
                    print(json.dumps(row, indent=2, ensure_ascii=False))
                matches += 1
    if not matches:
        print("No matching definitions.")
    return 0
