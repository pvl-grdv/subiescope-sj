"""Index SSM4 28.6 PIDGroup entries and their matches to saved ECU families and channels."""

import argparse
from collections import defaultdict
import csv
from hashlib import sha256
import json
from pathlib import Path
import re
import sys

if __package__:
    from .read_ssm4_pid_group import read_group
else:
    from read_ssm4_pid_group import read_group


GROUP_TAG = re.compile(r"\$[0-9A-Fa-f]{4}(?![0-9A-Fa-f])")


def saved_descriptions(path, channel_column, fields):
    result = {}
    with path.open(encoding="utf-8", newline="") as source:
        for row in csv.DictReader(source):
            key = int(row["family"]), int(row[channel_column])
            description = tuple(row[field] for field in fields)
            if result.setdefault(key, description) != description:
                raise ValueError(f"{path}: inconsistent descriptions for {key}")
    return result


def profile_memberships(path):
    profiles = defaultdict(set)
    with path.open(encoding="utf-8", newline="") as source:
        for row in csv.DictReader(source):
            family = int(row["family"])
            for channel in row["local_channel_ids"].split():
                profiles[family, int(channel)].add(row["profile"])
    if not profiles:
        raise ValueError(f"{path}: no profile channels")
    return profiles


def matched_rows(groups, profiles, monitors, freezes, project_families=None):
    rows = []
    # FACL and FCLT paths both contain the numeric family as their parent.
    for path in sorted(groups.glob("*/*/*")):
        if path.suffix.upper() not in {".FACL", ".FCLT"}:
            continue
        family = int(path.parent.name)
        data = path.read_bytes()
        digest = sha256(data).hexdigest()
        for ordinal, entry in enumerate(read_group(data), 1):
            key = family, entry.channel
            if project_families is None and key not in profiles:
                continue
            # A group may put its $-tag in either display field. Preserve both originals.
            tags = sorted(set(GROUP_TAG.findall(entry.name + " " + entry.label)))
            row = {
                "family": family, "local_channel": entry.channel,
                "group_name": entry.name, "group_label": entry.label, "group_tags": " ".join(tags),
                "in_monitor_recording": int(key in monitors), "in_freeze_descriptors": int(key in freezes),
                "profiles": json.dumps(sorted(profiles.get(key, ())), separators=(",", ":")),
                "group_path": path.relative_to(groups).as_posix(), "group_sha256": digest,
                "group_section": entry.section, "ordinal_in_group": ordinal,
            }
            if project_families is not None:
                row["in_saved_project"] = int(family in project_families)
                row["attribute"] = entry.attribute
                row["group_extra"] = entry.extra
            rows.append(row)
    if not rows:
        raise ValueError("no PIDGroup entries found for the requested selection")
    return sorted(rows, key=lambda r: (r["family"], r["local_channel"], r["group_path"], r["ordinal_in_group"]))


def channel_index(profiles, monitors, freezes, matches):
    grouped = defaultdict(list)
    for row in matches:
        grouped[row["family"], row["local_channel"]].append(row)
    for key in sorted(profiles):
        if key in monitors and key in freezes and monitors[key] != freezes[key]:
            raise ValueError(f"monitor and freeze descriptions differ for {key}")
        name, unit, kind = monitors.get(key, freezes.get(key, ("", "", "")))
        entries = grouped.get(key, [])
        # Keep each name together with its original label across spelling/format variants.
        displays = sorted({(r["group_name"], r["group_label"]) for r in entries})
        tags = sorted({tag for r in entries for tag in r["group_tags"].split()})
        yield {
            "family": key[0], "local_channel": key[1],
            "english_name": name, "unit": unit, "kind": kind,
            "group_display_variants": json.dumps(displays, ensure_ascii=False, separators=(",", ":")) if displays else "",
            "group_tags": " ".join(tags),
            "in_monitor_recording": int(key in monitors), "in_freeze_descriptors": int(key in freezes),
            "group_entry_count": len(entries), "profile_count": len(profiles[key]),
        }


def write_rows(stream, rows):
    # Two original display strings contain an embedded carriage return.
    writer = csv.DictWriter(stream, rows[0].keys(), quoting=csv.QUOTE_ALL, lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", type=Path, help="directory with saved-profiles, channels and freeze-channels CSVs")
    parser.add_argument("pidgroup", type=Path, help="regional SSM4 Data/PIDGroup directory")
    output = parser.add_mutually_exclusive_group()
    output.add_argument("--channel-index", action="store_true",
                        help="print one row per saved profile channel, including unnamed channels")
    output.add_argument("--all-groups", action="store_true",
                        help="include every PIDGroup entry, flagging ECU families found in modules.csv")
    args = parser.parse_args()
    try:
        profiles = profile_memberships(args.reports / "saved-profiles.csv")
        monitors = saved_descriptions(args.reports / "channels.csv", "saved_channel",
                                      ("display_name", "unit", "value_type"))
        freezes = saved_descriptions(args.reports / "freeze-channels.csv", "local_channel",
                                     ("english_name", "saved_unit", "kind"))
        families = None
        if args.all_groups:
            with (args.reports / "modules.csv").open(encoding="utf-8", newline="") as source:
                families = {int(row["family"]) for row in csv.DictReader(source)}
        matches = matched_rows(args.pidgroup, profiles, monitors, freezes, families)
        rows = list(channel_index(profiles, monitors, freezes, matches)) if args.channel_index else matches
        write_rows(sys.stdout, rows)
    except (OSError, KeyError, ValueError) as exc:
        parser.exit(1, f"{exc}\n")


if __name__ == "__main__":
    main()
