#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Inventory standard-ID classic CAN data frames in the Forester reference ZIP offline."""
import argparse
from array import array
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
from statistics import median
from zipfile import ZipFile


DBC = Path(__file__).resolve().parents[1] / "data/opendbc/generated/subaru_forester_2017_generated.dbc"

# This corpus has standard (three-digit) data IDs and microsecond precision.
# Keep the seconds and fractional fields separate to avoid float rounding.
FRAME = re.compile(rb"\((\d+)\.(\d{1,6})\)[ \t]+([!-~]+)[ \t]+"
                   rb"([0-7][0-9A-Fa-f]{2})#((?:[0-9A-Fa-f]{2}){0,8})")
MESSAGE = re.compile(r"^BO_ (\d+) (\w+): (\d+)\s")


def file_hash(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def dbc_messages(path):
    messages = {}
    current = None
    for line in path.read_text(encoding="utf-8").splitlines():
        match = MESSAGE.match(line)
        if match:
            address, name, size = match.groups()
            current = {"name": name, "size": int(size), "signals": 0}
            messages[f"{int(address):03X}"] = current
        elif current is not None and line.lstrip().startswith("SG_ "):
            current["signals"] += 1
    return messages


def frame_rate(frames, duration_us):
    if duration_us is None or duration_us <= 0:
        return None
    return round(frames * 1_000_000 / duration_us, 6)


def analyze_log(stream, size):
    digest = hashlib.sha256()
    counts = defaultdict(Counter)
    channels = Counter()
    previous_by_stream = {}
    periods = defaultdict(lambda: array("q"))
    first_seen = {}
    last_seen = {}
    byte_0 = Counter()
    byte_6 = Counter()
    first = last = max_gap = None
    invalid = reversals = equal = 0
    continuous = False
    for raw in stream:
        digest.update(raw)
        match = FRAME.fullmatch(raw.rstrip(b"\r\n"))
        if not match:
            invalid += 1
            previous_by_stream.clear()
            continuous = False
            continue
        sec, frac, channel, address, payload = match.groups()
        timestamp = int(sec) * 1_000_000 + int(frac.ljust(6, b"0"))
        if first is None:
            first = timestamp
        if last is not None:
            delta = timestamp - last
            if delta < 0:
                reversals += 1
                previous_by_stream.clear()
            elif delta == 0:
                equal += 1
            if continuous and delta >= 0:
                max_gap = delta if max_gap is None else max(max_gap, delta)
        last = timestamp
        continuous = True
        address = address.decode("ascii").upper()
        key = (channel, address)
        if key in previous_by_stream:
            periods[address].append(timestamp - previous_by_stream[key])
        previous_by_stream[key] = timestamp
        first_seen.setdefault(address, timestamp)
        last_seen[address] = timestamp
        channels[channel] += 1
        counts[address][str(len(payload) // 2)] += 1
        if address == "148":
            if payload:
                byte_0[payload[:2].decode().upper()] += 1
            if len(payload) >= 14:
                byte_6[payload[12:14].decode().upper()] += 1

    duration = None if first is None else last - first
    frames = sum(channels.values())
    ids = {}
    dlcs = Counter()
    for address, lengths in sorted(counts.items()):
        dlcs.update(lengths)
        intervals = periods[address]
        n = sum(lengths.values())
        ids[address] = {
            "frames": n, "dlc_counts": dict(lengths),
            "first_us": first_seen[address], "last_us": last_seen[address],
            "intervals": len(intervals),
            "median_period_us": median(intervals) if intervals else None,
            "max_period_us": max(intervals) if intervals else None,
            "frames_per_second": frame_rate(n, duration),
        }
    return {
        "sha256": digest.hexdigest(), "bytes": size, "frames": frames,
        "first_us": first, "last_us": last, "duration_us": duration,
        "frames_per_second": frame_rate(frames, duration), "max_frame_gap_us": max_gap,
        "invalid_lines": invalid, "timestamp_reversals": reversals, "equal_timestamps": equal,
        "interfaces": {ch.decode(): n for ch, n in channels.items()},
        "dlc_counts": dict(dlcs), "ids": ids,
        "id_148_bytes": {"byte_0": dict(byte_0), "byte_6": dict(byte_6)},
    }


def accessory_comparison(files):
    prefix = "attack-free/accessory-"
    names = [f"{prefix}{n}.log" for n in range(1, 5)]
    if not all(name in files for name in names):
        return None
    base = set.intersection(*(set(files[name]["ids"]) for name in names[:3]))
    fourth = files[names[3]]
    extra = sorted(set(fourth["ids"]) - base)
    rows = [fourth["ids"][addr] for addr in extra]
    start = fourth["first_us"]
    return {
        "common_ids": sorted(base), "extra_ids": extra,
        "extra_frames": sum(row["frames"] for row in rows),
        "first_extra_offset_us": min(row["first_us"] for row in rows) - start if rows else None,
        "last_extra_offset_us": max(row["last_us"] for row in rows) - start if rows else None,
    }


def analyze_archive(archive: Path, dbc: Path) -> dict:
    files = {}
    with ZipFile(archive) as source:
        for member in sorted(source.infolist(), key=lambda item: item.filename):
            path = PurePosixPath(member.filename)
            if path.suffix != ".log" or "__MACOSX" in path.parts or path.name.startswith("._"):
                continue
            if member.filename in files:
                raise ValueError(f"Duplicate log member: {member.filename}")
            with source.open(member) as stream:
                files[member.filename] = analyze_log(stream, member.file_size)
    if not files:
        raise ValueError("Archive contains no log members")

    definitions = dbc_messages(dbc)
    observed = defaultdict(Counter)
    dlcs = Counter()
    for member in files.values():
        dlcs.update(member["dlc_counts"])
        for address, row in member["ids"].items():
            observed[address].update(row["dlc_counts"])
    ids = {}
    for address, lengths in sorted(observed.items()):
        definition = definitions.get(address)
        if definition is None:
            status = "unknown"
        elif set(lengths) != {str(definition["size"])}:
            status = "length mismatch"
        elif definition["signals"] == 0:
            status = "empty definition"
        else:
            status = "size matches"
        ids[address] = {"frames": sum(lengths.values()), "dlc_counts": dict(lengths),
                        "dbc": definition, "dbc_status": status}

    return {
        "archive": archive.name, "archive_sha256": file_hash(archive),
        "dbc": dbc.name, "dbc_sha256": file_hash(dbc),
        "total_frames": sum(dlcs.values()), "duration_us": sum(f["duration_us"] or 0 for f in files.values()),
        "dlc_counts": dict(dlcs), "ids": ids, "files": files,
        "dbc_coverage_counts": dict(Counter(row["dbc_status"] for row in ids.values())),
        "absent_dbc_ids": {k: v for k, v in definitions.items() if k not in ids},
        "accessory_4_comparison": accessory_comparison(files),
    }


def inventory_markdown(report: dict) -> str:
    files = report["files"]
    ids = report["ids"]
    coverage = report["dbc_coverage_counts"]
    lines = [
        "# Forester 2017 reference capture ID inventory",
        "",
        f'{report["total_frames"]:,} frames across {len(files)} files contain {len(ids)} distinct standard CAN IDs.',
        "The DBC names and signal counts come from the pinned Forester DBC. A size match establishes structural coverage only.",
        "",
        f'{coverage.get("size matches", 0)} IDs match the DBC length and have upstream signals. '
        f'{coverage.get("length mismatch", 0)} have a length mismatch, {coverage.get("empty definition", 0)} '
        f'have an empty definition, and {coverage.get("unknown", 0)} are absent from the DBC. '
        'The final table section lists DBC messages absent from all files.',
        "",
        "The period range gives the smallest and largest per-file median in milliseconds. A singleton contributes no period.",
        "Each interval joins consecutive observations of the same ID on the same interface in one file.",
        "Malformed lines and backwards timestamps end the interval series. Rates in the JSON use frame count divided by file span.",
        "Interarrival summaries do not establish periodic transmission for rarely observed IDs.",
        "",
        "File-level counts, timestamps, periods, rates and hashes are available in the companion JSON output.",
        "",
        "| CAN ID | Frames | Files | DLC (bytes) | Per-file median range (ms) | DBC message | DBC bytes | Signals | Coverage |",
        "|---|---:|---:|---|---:|---|---:|---:|---|",
    ]
    for address, row in sorted(ids.items()):
        occurrences = [f["ids"][address] for f in files.values() if address in f["ids"]]
        periods = [f["median_period_us"] / 1000 for f in occurrences if f["median_period_us"] is not None]
        span = "—"
        if periods:
            lo, hi = min(periods), max(periods)
            low = f"{lo:.4f}".rstrip("0").rstrip(".")
            high = f"{hi:.4f}".rstrip("0").rstrip(".")
            span = low if lo == hi else f"{low}–{high}"
        lengths = ", ".join(sorted(row["dlc_counts"], key=int))
        definition = row["dbc"] or {}
        lines.append(f'| 0x{address} | {row["frames"]:,} | {len(occurrences)} | {lengths} | {span} | '
                     f'{definition.get("name", "—")} | {definition.get("size", "—")} | '
                     f'{definition.get("signals", "—")} | {row["dbc_status"]} |')
    lines.extend(["", "## DBC messages absent from the recordings", ""])
    for address, definition in sorted(report["absent_dbc_ids"].items()):
        lines.append(f'- 0x{address} {definition["name"]} ({definition["size"]} bytes, {definition["signals"]} signals).')
    if not report["absent_dbc_ids"]:
        lines.append("Every DBC message ID appeared in the recordings.")
    return "\n".join(lines) + "\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, required=True, help="Reference ZIP containing the selected .log files")
    parser.add_argument("--dbc", type=Path, default=DBC)
    parser.add_argument("--json", type=Path, default=Path("analysis.json"))
    parser.add_argument("--markdown", type=Path, default=Path("inventory.md"))
    parser.add_argument("--check", action="store_true", help="Compare against saved outputs without writing.")
    args = parser.parse_args()
    report = analyze_archive(args.archive, args.dbc)
    outputs = [(args.json, json.dumps(report, indent=2, sort_keys=True) + "\n"),
               (args.markdown, inventory_markdown(report))]
    stale = False
    for path, value in outputs:
        data = value.encode("utf-8")
        if args.check:
            if not path.is_file() or path.read_bytes() != data:
                print(f"Inventory differs: {path}")
                stale = True
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
    return int(stale)


if __name__ == "__main__":
    raise SystemExit(main())
